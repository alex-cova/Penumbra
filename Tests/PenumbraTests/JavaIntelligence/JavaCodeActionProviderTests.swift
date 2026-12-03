import XCTest
import EditorIntelligence
@testable import JavaIntelligence

final class JavaCodeActionProviderTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("java-actions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private let cannotFind = """
    cannot find symbol
      symbol:   class ArrayList
      location: class T
    """

    func testOffersEveryImportCandidateForAnUnresolvedClass() async throws {
        let provider = try await makeProvider(sources: [
            ("java/util/ArrayList.java", "package java.util; public class ArrayList { }"),
            ("org/acme/ArrayList.java", "package org.acme; public class ArrayList { }"),
            ("org/hidden/ArrayList.java", "package org.hidden; class ArrayList { }")
        ])
        let source = "class T {\n    ArrayList<String> names;\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "ArrayList"), at: position(of: "ArrayList", in: source),
            diagnostics: [diagnostic(cannotFind, line: 1, column: 4)]
        )
        XCTAssertEqual(actions.map(\.title), ["Import 'java.util.ArrayList'", "Import 'org.acme.ArrayList'"])
        XCTAssertEqual(actions.map(\.isPreferred), [true, false])
        XCTAssertEqual(apply(actions[0], to: source), "import java.util.ArrayList;\n\nclass T {\n    ArrayList<String> names;\n}\n")
    }

    func testImportIsInsertedInSortedPositionAmongExistingImports() async throws {
        let provider = try await makeProvider(sources: [("java/util/ArrayList.java", "package java.util; public class ArrayList { }")])
        let source = "package demo;\n\nimport java.io.File;\nimport java.util.Set;\n\nclass T {\n    ArrayList<File> a; Set<File> s;\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "ArrayList"), at: position(of: "ArrayList", in: source),
            diagnostics: [diagnostic(cannotFind, line: 6, column: 4)]
        )
        let action = try XCTUnwrap(actions.first)
        XCTAssertEqual(
            apply(action, to: source),
            "package demo;\n\nimport java.io.File;\nimport java.util.ArrayList;\nimport java.util.Set;\n\nclass T {\n    ArrayList<File> a; Set<File> s;\n}\n"
        )
    }

    func testDiagnosticsOnOtherLinesAreIgnored() async throws {
        let provider = try await makeProvider(sources: [("java/util/ArrayList.java", "package java.util; public class ArrayList { }")])
        let source = "class T {\n    int a;\n    ArrayList<String> names;\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "int a"), at: position(of: "int a", in: source),
            diagnostics: [diagnostic(cannotFind, line: 2, column: 4)]
        )
        XCTAssertTrue(actions.isEmpty)
    }

    func testOfferedOrganizeImportsWhenSomeImportIsUnused() async throws {
        let provider = try await makeProvider(sources: [])
        let source = "import java.util.List;\nimport java.util.Set;\n\nclass T { Set<String> s; }\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "class"), at: position(of: "class", in: source), diagnostics: []
        )
        let action = try XCTUnwrap(actions.first)
        XCTAssertEqual(action.kind, CodeAction.organizeImportsKind)
        XCTAssertEqual(action.title, "Optimize imports (remove 1 unused)")
        XCTAssertEqual(apply(action, to: source), "import java.util.Set;\n\nclass T { Set<String> s; }\n")
    }

    func testOnlySortingIsOfferedAsSortImports() async throws {
        let provider = try await makeProvider(sources: [])
        let source = "import java.util.Set;\nimport java.io.File;\n\nclass T { Set<String> s; File f; }\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "class"), at: position(of: "class", in: source), diagnostics: []
        )
        let action = try XCTUnwrap(actions.first)
        XCTAssertEqual(action.title, "Sort imports")
        XCTAssertEqual(apply(action, to: source), "import java.io.File;\nimport java.util.Set;\n\nclass T { Set<String> s; File f; }\n")
    }

    func testNoActionsWhenNothingIsWrongOrForOtherLanguages() async throws {
        let provider = try await makeProvider(sources: [])
        let clean = "import java.util.Set;\n\nclass T { Set<String> s; }\n"
        let none = await provider.codeActions(
            for: document(clean, caretAt: "class"), at: position(of: "class", in: clean), diagnostics: []
        )
        XCTAssertTrue(none.isEmpty)
        let other = await provider.codeActions(
            for: document("import java.util.List;\n", caretAt: "import", language: "swift"),
            at: position(of: "import", in: "import java.util.List;\n"), diagnostics: []
        )
        XCTAssertTrue(other.isEmpty)
    }

    func testAddOverrideQuickFixForMissingOverrideInspection() async throws {
        let provider = try await makeProvider(sources: [("Base.java", "class Base { void run() { } }")])
        let source = "class Child extends Base { void run() { } }"
        let runOffset = (source as NSString).range(of: "run").location
        let start = TextPosition(line: 0, column: runOffset, utf16Offset: runOffset)
        let end = TextPosition(line: 0, column: runOffset + 3, utf16Offset: runOffset + 3)
        let diagnostic = Diagnostic(
            severity: .warning, message: "missing override", range: TextRange(start: start, end: end),
            source: "java-inspection", code: "missing-override"
        )
        let actions = await provider.codeActions(
            for: document(source, caretAt: "void run"), at: position(of: "void run", in: source), diagnostics: [diagnostic]
        )
        let action = try XCTUnwrap(actions.first)
        XCTAssertEqual(action.title, "Add @Override")
        XCTAssertTrue(apply(action, to: source).contains("@Override"))
    }

    func testImportIsOfferedFromTheIndexWithoutACompilerDiagnostic() async throws {
        let provider = try await makeProvider(sources: [
            ("java/util/ArrayList.java", "package java.util; public class ArrayList { }"),
            ("org/acme/ArrayList.java", "package org.acme; public class ArrayList { }"),
            ("org/hidden/ArrayList.java", "package org.hidden; class ArrayList { }")
        ])
        let source = "class T {\n    ArrayList<String> names;\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "ArrayList"), at: position(of: "ArrayList", in: source), diagnostics: []
        )
        XCTAssertEqual(actions.map(\.title), ["Import 'java.util.ArrayList'", "Import 'org.acme.ArrayList'"])
    }

    func testImportFixesStayWhenOnTheFlyIsOff() async throws {
        let provider = try await makeProvider(sources: [
            ("java/util/ArrayList.java", "package java.util; public class ArrayList { }")
        ])
        await provider.setImportPolicy(JavaImportPolicy(addUnambiguousImportsOnTheFly: false))
        let source = "class T {\n    ArrayList<String> names;\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "ArrayList"), at: position(of: "ArrayList", in: source), diagnostics: []
        )
        XCTAssertEqual(actions.map(\.title), ["Import 'java.util.ArrayList'"])
    }

    func testAnExcludedClassIsOmittedFromImportFixes() async throws {
        let provider = try await makeProvider(sources: [
            ("java/util/ArrayList.java", "package java.util; public class ArrayList { }"),
            ("org/acme/ArrayList.java", "package org.acme; public class ArrayList { }")
        ])
        await provider.setImportPolicy(JavaImportPolicy(excluded: ["java.util.ArrayList"]))
        let source = "class T {\n    ArrayList<String> names;\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "ArrayList"), at: position(of: "ArrayList", in: source), diagnostics: []
        )
        XCTAssertEqual(actions.map(\.title), ["Import 'org.acme.ArrayList'"])
    }

    func testAnUnqualifiedCallOffersAStaticImport() async throws {
        let provider = try await makeProvider(sources: [
            ("demo/Helpers.java", "package demo; public class Helpers { public static int answer() { return 1; } }")
        ])
        let source = "class T {\n    int n = answer();\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "answer"), at: position(of: "answer", in: source), diagnostics: []
        )
        XCTAssertEqual(actions.map(\.title), ["Import static 'demo.Helpers.answer'"])
        XCTAssertTrue(apply(actions[0], to: source).contains("import static demo.Helpers.answer;"))
    }

    func testAnExcludedStaticMemberIsOmitted() async throws {
        let provider = try await makeProvider(sources: [
            ("demo/Helpers.java", "package demo; public class Helpers { public static int answer() { return 1; } }")
        ])
        await provider.setImportPolicy(JavaImportPolicy(staticMemberClasses: ["-demo.Helpers.answer"]))
        let source = "class T {\n    int n = answer();\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "answer"), at: position(of: "answer", in: source), diagnostics: []
        )
        XCTAssertTrue(actions.isEmpty)
    }

    func testAStarImportCanBeReplacedWithTheClassesItCovers() async throws {
        let provider = try await makeProvider(sources: [
            ("java/util/List.java", "package java.util; public class List { }"),
            ("java/util/Map.java", "package java.util; public class Map { }")
        ])
        let source = "import java.util.*;\n\nclass T { List<String> a; Map<String, String> b; }\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "java.util.*"), at: position(of: "java.util.*", in: source), diagnostics: []
        )
        let action = try XCTUnwrap(actions.first { $0.title == "Replace with single class imports" })
        XCTAssertEqual(
            apply(action, to: source),
            "import java.util.List;\nimport java.util.Map;\n\nclass T { List<String> a; Map<String, String> b; }\n"
        )
    }

    func testAnAmbiguousStarImportIsNotExpanded() async throws {
        let provider = try await makeProvider(sources: [
            ("java/util/List.java", "package java.util; public class List { }"),
            ("java/awt/List.java", "package java.awt; public class List { }")
        ])
        let source = "import java.util.*;\n\nclass T { List names; }\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "java.util.*"), at: position(of: "java.util.*", in: source), diagnostics: []
        )
        XCTAssertFalse(actions.contains { $0.title == "Replace with single class imports" })
    }

    func testSymbolClassNameParsing() {
        XCTAssertEqual(JavaCodeActionProvider.symbolClassName(in: cannotFind), "ArrayList")
        XCTAssertNil(JavaCodeActionProvider.symbolClassName(in: "cannot find symbol\n  symbol:   variable foo"))
    }

    // MARK: - Helpers

    private func makeProvider(sources: [(path: String, source: String)]) async throws -> JavaCodeActionProvider {
        var stubs: [JavaClassStub] = []
        for (path, source) in sources {
            let url = scratch.appendingPathComponent("src/\(path)")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try source.write(to: url, atomically: true, encoding: .utf8)
            stubs.append(contentsOf: JavaSourceStubBuilder.build(source: source, url: url).classes)
        }
        let shard = scratch.appendingPathComponent("\(UUID().uuidString).idx")
        try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
        let index = JavaIndex()
        await index.setSources([.init(precedence: 1, reader: try JavaIndexShardReader(url: shard))])
        return JavaCodeActionProvider(index: index)
    }

    private func position(of marker: String, in source: String) -> TextPosition {
        let offset = (source as NSString).range(of: marker).location
        return JavaNavigationText.position(utf16Offset: offset, in: source)
    }

    private func document(_ source: String, caretAt marker: String, language: String = "java") -> Document {
        let caret = position(of: marker, in: source)
        return Document(
            url: scratch.appendingPathComponent("T.java"), displayName: "T.java",
            contentSnapshot: TextSnapshot(version: 0, text: source),
            selection: Selection(range: TextRange(start: caret, end: caret)),
            cursor: Cursor(position: caret),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: language
        )
    }

    private func diagnostic(_ message: String, line: Int, column: Int) -> Diagnostic {
        let start = TextPosition(line: line, column: column, utf16Offset: column)
        let end = TextPosition(line: line, column: column + 9, utf16Offset: column + 9)
        return Diagnostic(severity: .error, message: message, range: TextRange(start: start, end: end), source: "javac")
    }

    private func keyedDiagnostic(
        _ message: String, code: String, covering name: String, through endAnchor: String? = nil, in source: String
    ) -> Diagnostic {
        let offset = (source as NSString).range(of: name).location
        XCTAssertGreaterThanOrEqual(offset, 0, "anchor \(name) missing")
        let start = JavaNavigationText.position(utf16Offset: offset, in: source)
        let endOffset: Int
        if let endAnchor {
            let endStart = (source as NSString).range(of: endAnchor).location
            XCTAssertGreaterThanOrEqual(endStart, 0, "anchor \(endAnchor) missing")
            endOffset = endStart + endAnchor.utf16.count
        } else {
            endOffset = offset + name.utf16.count
        }
        let end = JavaNavigationText.position(utf16Offset: endOffset, in: source)
        return Diagnostic(severity: .error, message: message, range: TextRange(start: start, end: end), source: "javac", code: code)
    }

    // MARK: - Key-driven compiler fixes

    func testImportIsOfferedForAKeyedDiagnostic() async throws {
        let provider = try await makeProvider(sources: [
            ("java/util/ArrayList.java", "package java.util; public class ArrayList { }"),
        ])
        let source = "class T {\n    ArrayList<String> names;\n}\n"
        // IntelliJ phrasing, no "cannot find symbol": the code carries the meaning.
        let actions = await provider.codeActions(
            for: document(source, caretAt: "ArrayList"), at: position(of: "ArrayList", in: source),
            diagnostics: [keyedDiagnostic(
                "Cannot resolve symbol 'ArrayList'", code: "javac:compiler.err.cant.resolve",
                covering: "ArrayList", in: source
            )]
        )
        XCTAssertEqual(actions.map(\.title), ["Import 'java.util.ArrayList'"])
        XCTAssertEqual(apply(actions[0], to: source), "import java.util.ArrayList;\n\nclass T {\n    ArrayList<String> names;\n}\n")
    }

    func testUnreportedExceptionOffersThrowsAndSurround() async throws {
        let provider = try await makeProvider(sources: [])
        let source = "import java.io.OutputStream;\n\nclass T {\n    void save(OutputStream out) {\n        out.write(1);\n    }\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "out.write"), at: position(of: "out.write", in: source),
            diagnostics: [keyedDiagnostic(
                "unreported exception java.io.IOException; must be caught or declared to be thrown",
                code: "javac:compiler.err.unreported.exception.need.to.catch.or.throw",
                covering: "out.write(1)", in: source
            )]
        )
        XCTAssertEqual(actions.map(\.title), ["Add throws java.io.IOException to 'save'", "Surround with try/catch"])
        XCTAssertEqual(
            apply(actions[0], to: source),
            "import java.io.OutputStream;\n\nclass T {\n    void save(OutputStream out) throws java.io.IOException {\n        out.write(1);\n    }\n}\n"
        )
        XCTAssertEqual(
            apply(actions[1], to: source),
            "import java.io.OutputStream;\n\nclass T {\n    void save(OutputStream out) {\n        try {\n            out.write(1);\n        } catch (java.io.IOException e) {\n            e.printStackTrace();\n        }\n    }\n}\n"
        )
    }

    func testImplementMethodsOfferedForAbstractClass() async throws {
        let provider = try await makeProvider(sources: [
            ("D.java", "public interface D {\n    String convert(int value);\n}\n"),
        ])
        let source = "class C implements D {\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "C implements"), at: position(of: "C implements", in: source),
            diagnostics: [keyedDiagnostic(
                "C is not abstract and does not override abstract method convert(int) in D",
                code: "javac:compiler.err.does.not.override.abstract",
                covering: "class C implements D {", in: source
            )]
        )
        XCTAssertEqual(actions.map(\.title), ["Implement methods"])
        XCTAssertEqual(
            apply(actions[0], to: source),
            "class C implements D {\n    @Override\n    public String convert(int value) {\n        return null;\n    }\n}\n"
        )
    }

    func testCreateMethodOfferedForAnUnresolvedCall() async throws {
        let provider = try await makeProvider(sources: [])
        let source = "class T {\n    void run(String name) {\n        helper(1, name);\n    }\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "helper"), at: position(of: "helper", in: source),
            diagnostics: [keyedDiagnostic(
                "cannot find symbol\n  symbol:   method helper(int,java.lang.String)\n  location: class T",
                code: "javac:compiler.err.cant.resolve.location.args", covering: "helper", in: source)]
        )
        let fix = try XCTUnwrap(actions.first { $0.title == "Create method 'helper'" })
        XCTAssertEqual(
            apply(fix, to: source),
            "class T {\n    void run(String name) {\n        helper(1, name);\n    }\n\n    private void helper(int i, String s) {\n    }\n}\n")
    }

    func testCreateMethodIsStaticInAStaticContextAndNotOfferedWithAReceiver() async throws {
        let provider = try await makeProvider(sources: [])
        let staticSource = "class T {\n    static void main() {\n        go();\n    }\n}\n"
        let diagnostic = keyedDiagnostic(
            "cannot find symbol\n  symbol:   method go()\n  location: class T",
            code: "javac:compiler.err.cant.resolve.location.args", covering: "go", in: staticSource)
        let actions = await provider.codeActions(
            for: document(staticSource, caretAt: "go"), at: position(of: "go", in: staticSource), diagnostics: [diagnostic])
        let fix = try XCTUnwrap(actions.first { $0.title == "Create method 'go'" })
        XCTAssertTrue(apply(fix, to: staticSource).contains("private static void go() {"))

        let receiver = "class T {\n    void run(Object o) {\n        o.go();\n    }\n}\n"
        let other = await provider.codeActions(
            for: document(receiver, caretAt: "go"), at: position(of: "go", in: receiver),
            diagnostics: [keyedDiagnostic(
                "cannot find symbol\n  symbol:   method go()\n  location: variable o of type Object",
                code: "javac:compiler.err.cant.resolve.location.args", covering: "go", in: receiver)])
        XCTAssertNil(other.first { $0.title.hasPrefix("Create method") })
    }

    func testCreateLocalVariableOfferedForAnAssignmentToAnUnknownName() async throws {
        let provider = try await makeProvider(sources: [])
        let source = "class T {\n    void run() {\n        total = 5;\n    }\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "total"), at: position(of: "total", in: source),
            diagnostics: [keyedDiagnostic(
                "cannot find symbol\n  symbol:   variable total\n  location: class T",
                code: "javac:compiler.err.cant.resolve.location", covering: "total", in: source)]
        )
        let fix = try XCTUnwrap(actions.first { $0.title == "Create local variable 'total'" })
        XCTAssertEqual(apply(fix, to: source), "class T {\n    void run() {\n        var total = 5;\n    }\n}\n")
    }

    func testCreateFieldOfferedForAnAssignmentOfALiteralAndDeclinedWithoutAKnownType() async throws {
        let message = "cannot find symbol\n  symbol:   variable total\n  location: class T"
        let key = "location"
        let source = "class T {\n    void run() {\n        total = 5L;\n    }\n}\n"
        let field = try await fix("Create field 'total'", key: "cant.resolve.\(key)", message: message, covering: "total", in: source)
        XCTAssertEqual(field, "class T {\n    void run() {\n        total = 5L;\n    }\n\n    private long total;\n}\n")

        let staticSource = "class T {\n    static void run() {\n        name = new StringBuilder();\n    }\n}\n"
        let staticField = try await fix(
            "Create field 'name'", key: "cant.resolve.\(key)", message: message.replacingOccurrences(of: "total", with: "name"),
            covering: "name", in: staticSource)
        XCTAssertTrue(try XCTUnwrap(staticField).contains("private static StringBuilder name;"))

        let unknown = "class T {\n    void run() {\n        total = compute();\n    }\n}\n"
        let none = try await fix("Create field 'total'", key: "cant.resolve.\(key)", message: message, covering: "total", in: unknown)
        XCTAssertNil(none)
    }

    func testCreateClassPlansANewFileBesideTheCurrentOne() async throws {
        let provider = try await makeProvider(sources: [])
        let source = "package com.acme;\n\nclass T implements Walker {\n    Helper h;\n}\n"
        let url = URL(fileURLWithPath: "/proj/src/main/java/com/acme/T.java")
        func actions(for name: String, symbol: String) async -> [CodeAction] {
            let diagnostic = keyedDiagnostic(
                "cannot find symbol\n  symbol: class \(symbol)", code: "javac:compiler.err.cant.resolve", covering: name, in: source)
            return await provider.codeActions(
                for: document(source, caretAt: name), at: position(of: name, in: source), diagnostics: [diagnostic])
        }
        let helperActions = await actions(for: "Helper", symbol: "Helper")
        let helper = try XCTUnwrap(helperActions.first { $0.title == "Create class 'Helper'" })
        let created = try XCTUnwrap(helper.workspacePlan?.fileCreations.first)
        XCTAssertTrue(created.url.path.hasSuffix("/com/acme/Helper.java"), created.url.path)
        XCTAssertEqual(created.contents, "package com.acme;\n\npublic class Helper {\n}\n")
        XCTAssertTrue(helper.edits.isEmpty)
        let walker = await actions(for: "Walker", symbol: "Walker")
        XCTAssertNotNil(walker.first { $0.title == "Create interface 'Walker'" })
    }

    func testCastOfferedForALossyConversion() async throws {
        let provider = try await makeProvider(sources: [])
        let source = "class T {\n    void run(double d) {\n        int i = d * 2;\n    }\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "d * 2"), at: position(of: "d * 2", in: source),
            diagnostics: [keyedDiagnostic(
                "incompatible types: possible lossy conversion from double to int",
                code: "javac:compiler.err.prob.found.req", covering: "d * 2", in: source)]
        )
        let fix = try XCTUnwrap(actions.first { $0.title == "Cast to 'int'" })
        XCTAssertEqual(apply(fix, to: source), "class T {\n    void run(double d) {\n        int i = (int) (d * 2);\n    }\n}\n")
    }

    private func fix(_ title: String, key: String, message: String, covering: String, in source: String, caretAt: String? = nil) async throws -> String? {
        let provider = try await makeProvider(sources: [])
        let actions = await provider.codeActions(
            for: document(source, caretAt: caretAt ?? covering), at: position(of: caretAt ?? covering, in: source),
            diagnostics: [keyedDiagnostic(message, code: "javac:compiler.err.\(key)", covering: covering, in: source)])
        return actions.first { $0.title == title }.map { apply($0, to: source) }
    }

    func testInitializeVariableGivesTheDeclarationItsDefault() async throws {
        let source = "class T {\n    void run() {\n        int x;\n        System.out.println(x);\n    }\n}\n"
        let result = try await fix("Initialize variable 'x'", key: "var.might.not.have.been.initialized",
                                   message: "variable x might not have been initialized", covering: "x);", in: source)
        XCTAssertEqual(result, "class T {\n    void run() {\n        int x = 0;\n        System.out.println(x);\n    }\n}\n")
    }

    func testMakeStaticOffersTheDeclaredMemberAndKeepsItsOtherModifiers() async throws {
        let source = "class T {\n    private int count;\n    void helper() {}\n    static void run() {\n        helper();\n        count = 3;\n    }\n}\n"
        let method = try await fix("Make 'helper' static", key: "non-static.cant.be.ref",
                                   message: "non-static method helper() cannot be referenced from a static context", covering: "helper();", in: source)
        XCTAssertEqual(method, "class T {\n    private int count;\n    static void helper() {}\n    static void run() {\n        helper();\n        count = 3;\n    }\n}\n")
        let field = try await fix("Make 'count' static", key: "non-static.cant.be.ref",
                                  message: "non-static variable count cannot be referenced from a static context", covering: "count = 3", in: source)
        XCTAssertEqual(field, "class T {\n    private static int count;\n    void helper() {}\n    static void run() {\n        helper();\n        count = 3;\n    }\n}\n")
    }

    func testRemoveFinalOnAReassignedLocalAndField() async throws {
        let local = "class T {\n    void run() {\n        final int y = 1;\n        y = 2;\n    }\n}\n"
        let result = try await fix("Remove 'final' from 'y'", key: "cant.assign.val.to.var",
                                   message: "cannot assign a value to final variable y", covering: "y = 2", in: local)
        XCTAssertEqual(result, "class T {\n    void run() {\n        int y = 1;\n        y = 2;\n    }\n}\n")
        let field = "class T {\n    private final int n = 1;\n    void run() {\n        n = 2;\n    }\n}\n"
        let fieldResult = try await fix("Remove 'final' from 'n'", key: "cant.assign.val.to.var",
                                        message: "cannot assign a value to final variable n", covering: "n = 2", in: field)
        XCTAssertEqual(fieldResult, "class T {\n    private int n = 1;\n    void run() {\n        n = 2;\n    }\n}\n")
    }

    func testInsertSemicolonFromTheSyntaxProblemThatReplacesJavacsOwn() async throws {
        let source = "class T {\n    int n;\n    void run() {\n        n = 3\n    }\n}\n"
        let offset = (source as NSString).range(of: "3\n").location
        let diagnostic = Diagnostic(
            severity: .error, message: "';' expected",
            range: TextRange(start: JavaNavigationText.position(utf16Offset: offset, in: source), end: JavaNavigationText.position(utf16Offset: offset + 1, in: source)),
            source: "java-syntax", code: "syntax")
        let provider = try await makeProvider(sources: [])
        let actions = await provider.codeActions(for: document(source, caretAt: "3\n"), at: position(of: "3\n", in: source), diagnostics: [diagnostic])
        let action = try XCTUnwrap(actions.first { $0.title == "Insert ';'" })
        XCTAssertEqual(apply(action, to: source), "class T {\n    int n;\n    void run() {\n        n = 3;\n    }\n}\n")
    }

    func testInsertSemicolonWhereTheCompilerSaysItIsExpected() async throws {
        let source = "class T {\n    int n;\n    void run() {\n        n = 3\n    }\n}\n"
        let offset = (source as NSString).range(of: "3\n").location + 1
        let start = JavaNavigationText.position(utf16Offset: offset, in: source)
        let diagnostic = Diagnostic(severity: .error, message: "';' expected", range: TextRange(start: start, end: start),
                                    source: "javac", code: "javac:compiler.err.expected")
        let provider = try await makeProvider(sources: [])
        let actions = await provider.codeActions(for: document(source, caretAt: "3\n"), at: position(of: "3\n", in: source), diagnostics: [diagnostic])
        let action = try XCTUnwrap(actions.first { $0.title == "Insert ';'" })
        XCTAssertEqual(apply(action, to: source), "class T {\n    int n;\n    void run() {\n        n = 3;\n    }\n}\n")
    }

    func testRemoveOverrideDeletesTheAnnotationLine() async throws {
        let source = "class K {\n    @Override\n    public String nope() { return \"\"; }\n}\n"
        let result = try await fix("Remove '@Override'", key: "method.does.not.override.superclass",
                                   message: "nope() in K does not override or implement a method from a supertype", covering: "@Override", in: source)
        XCTAssertEqual(result, "class K {\n    public String nope() { return \"\"; }\n}\n")
        let inline = "class K {\n    @Override public String nope() { return \"\"; }\n}\n"
        let inlineResult = try await fix("Remove '@Override'", key: "method.does.not.override.superclass",
                                         message: "nope() in K does not override or implement a method from a supertype", covering: "@Override", in: inline)
        XCTAssertEqual(inlineResult, "class K {\n    public String nope() { return \"\"; }\n}\n")
    }

    func testRemoveUnreachableStatementDeletesItsLine() async throws {
        let source = "class L {\n    void a() {\n        return;\n        System.out.println();\n        int k = 1;\n    }\n}\n"
        let result = try await fix("Remove unreachable statement", key: "unreachable.stmt",
                                   message: "unreachable statement", covering: "System.out.println();", in: source)
        XCTAssertEqual(result, "class L {\n    void a() {\n        return;\n        int k = 1;\n    }\n}\n")
    }

    func testReplaceWithAssignmentOnlyWhenTheEarlierDeclarationHasTheSameType() async throws {
        let same = "class K {\n    void a() {\n        int x = 1;\n        int x = 2;\n    }\n}\n"
        let result = try await fix("Replace with assignment to 'x'", key: "already.defined",
                                   message: "variable x is already defined in method a()", covering: "x = 2", in: same)
        XCTAssertEqual(result, "class K {\n    void a() {\n        int x = 1;\n        x = 2;\n    }\n}\n")
        // The warm server reports the span of the whole declaration.
        let whole = try await fix("Replace with assignment to 'x'", key: "already.defined",
                                  message: "variable x is already defined in method a()", covering: "int x = 2;", in: same)
        XCTAssertEqual(whole, result)
        let qualified = try await fix("Change type of 'n' to 'String'", key: "prob.found.req",
                                      message: "incompatible types: java.lang.String cannot be converted to int", covering: "\"text\"",
                                      in: "class K {\n    void a() {\n        int n = \"text\";\n    }\n}\n")
        XCTAssertEqual(qualified, "class K {\n    void a() {\n        String n = \"text\";\n    }\n}\n")
        let other = "class K {\n    void a() {\n        String x = \"\";\n        int x = 2;\n    }\n}\n"
        let none = try await fix("Replace with assignment to 'x'", key: "already.defined",
                                 message: "variable x is already defined in method a()", covering: "x = 2", in: other)
        XCTAssertNil(none)
    }

    func testChangeTypeOfTheVariableOrTheReturnType() async throws {
        let local = "class K {\n    void a() {\n        int n = \"text\";\n    }\n}\n"
        let variable = try await fix("Change type of 'n' to 'String'", key: "prob.found.req",
                                     message: "incompatible types: String cannot be converted to int", covering: "\"text\"", in: local)
        XCTAssertEqual(variable, "class K {\n    void a() {\n        String n = \"text\";\n    }\n}\n")
        let method = "class K {\n    String b() { return 5; }\n}\n"
        let returnType = try await fix("Change return type of 'b' to 'int'", key: "prob.found.req",
                                       message: "incompatible types: int cannot be converted to String", covering: "5", in: method)
        XCTAssertEqual(returnType, "class K {\n    int b() { return 5; }\n}\n")
        let capture = try await fix("Change type of 'n' to 'capture of ?'", key: "prob.found.req",
                                    message: "incompatible types: capture of ? cannot be converted to int", covering: "\"text\"", in: local)
        XCTAssertNil(capture)
    }

    func testAddMethodBodyUsesTheReturnTypesDefault() async throws {
        let source = "class K {\n    void c();\n    int d();\n}\n"
        let voidResult = try await fix("Add method body", key: "missing.meth.body.or.decl.abstract",
                                       message: "method c() in K is missing a method body, or should be declared abstract", covering: "c()", in: source)
        XCTAssertEqual(voidResult, "class K {\n    void c() {\n    }\n    int d();\n}\n")
        let intResult = try await fix("Add method body", key: "missing.meth.body.or.decl.abstract",
                                      message: "method d() in K is missing a method body, or should be declared abstract", covering: "d()", in: source)
        XCTAssertEqual(intResult, "class K {\n    void c();\n    int d() {\n        return 0;\n    }\n}\n")
    }

    func testRemoveCatchClauseNeedsAnotherHandlerToLeaveTheTryValid() async throws {
        let two = "class M {\n    void d() {\n        try { int q = 1; } catch (IOException e) { } catch (Exception e) { }\n    }\n}\n"
        let result = try await fix("Remove catch clause", key: "except.never.thrown.in.try",
                                   message: "exception IOException is never thrown in body of corresponding try statement", covering: "catch (IOException e) { }", in: two)
        XCTAssertEqual(result, "class M {\n    void d() {\n        try { int q = 1; } catch (Exception e) { }\n    }\n}\n")
        let one = "class M {\n    void d() {\n        try { int q = 1; } catch (IOException e) { }\n    }\n}\n"
        let none = try await fix("Remove catch clause", key: "except.never.thrown.in.try",
                                 message: "exception IOException is never thrown in body of corresponding try statement", covering: "catch (IOException e) { }", in: one)
        XCTAssertNil(none)
    }

    func testWrongArgumentCountFixesTheCallNotTheDeclaration() async throws {
        let source = "class T {\n    T(String s) {}\n    void take(int a) {}\n    void run() {\n        take(1, \"x\");\n        take();\n        new T();\n    }\n}\n"
        let extra = try await fix("Remove extra argument", key: "cant.apply.symbol",
            message: "method take in class T cannot be applied to given types;\n  required: int\n  found:    int,java.lang.String\n  reason: actual and formal argument lists differ in length",
            covering: "take(1, \"x\")", in: source)
        XCTAssertEqual(extra, source.replacingOccurrences(of: "take(1, \"x\")", with: "take(1)"))
        let missing = try await fix("Add missing argument", key: "cant.apply.symbol",
            message: "method take in class T cannot be applied to given types;\n  required: int\n  found:    no arguments\n  reason: actual and formal argument lists differ in length",
            covering: "take()", in: source)
        XCTAssertEqual(missing, source.replacingOccurrences(of: "take();", with: "take(0);"))
        let constructor = try await fix("Add missing argument", key: "cant.apply.symbol",
            message: "constructor T in class T cannot be applied to given types;\n  required: String\n  found:    no arguments\n  reason: actual and formal argument lists differ in length",
            covering: "new T()", in: source)
        XCTAssertEqual(constructor, source.replacingOccurrences(of: "new T()", with: "new T(null)"))
        // A different leading type is a different problem: no call-site fix.
        let mismatch = try await fix("Remove extra argument", key: "cant.apply.symbol",
            message: "method take in class T cannot be applied to given types;\n  required: int\n  found:    String,int\n  reason: actual and formal argument lists differ in length",
            covering: "take(1, \"x\")", in: source)
        XCTAssertNil(mismatch)
    }

    func testMakePublicNeedsTheOwnerInThisFile() async throws {
        let source = "class Box { private int secret; private int peek() { return 1; } }\nclass T {\n    int a(Box b) { return b.secret + b.peek(); }\n}\n"
        let field = try await fix("Make 'secret' public", key: "report.access", message: "secret has private access in Box", covering: "secret +", in: source)
        XCTAssertEqual(field, source.replacingOccurrences(of: "private int secret", with: "public int secret"))
        let method = try await fix("Make 'peek' public", key: "report.access", message: "peek() has private access in Box", covering: "b.peek()", in: source, caretAt: "b.peek()")
        XCTAssertEqual(method, source.replacingOccurrences(of: "private int peek", with: "public int peek"))
        let elsewhere = try await fix("Make 'secret' public", key: "report.access", message: "secret has private access in Other", covering: "secret +", in: source)
        XCTAssertNil(elsewhere)
    }

    func testMakeNotAbstractForAClassOfThisFile() async throws {
        let source = "abstract class Shape {}\nclass T {\n    void a() { new Shape(); }\n}\n"
        let result = try await fix("Make 'Shape' not abstract", key: "abstract.cant.be.instantiated",
                                   message: "Shape is abstract; cannot be instantiated", covering: "new Shape()", in: source)
        XCTAssertEqual(result, "class Shape {}\nclass T {\n    void a() { new Shape(); }\n}\n")
    }

    func testRenameThePublicClassToItsFileName() async throws {
        let source = "public class Other {\n    Other() {}\n    Other make() { return new Other(); }\n}\n"
        let result = try await fix("Rename class 'Other' to 'T'", key: "class.public.should.be.in.file",
                                   message: "class Other is public, should be declared in a file named Other.java", covering: "Other {", in: source)
        XCTAssertEqual(result, "public class T {\n    T() {}\n    T make() { return new T(); }\n}\n")
    }

    func testAddReturnOfferedForMissingReturn() async throws {
        let provider = try await makeProvider(sources: [])
        let source = "class T {\n    int get() {\n        int x = 1;\n    }\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "int x"), at: position(of: "int x", in: source),
            diagnostics: [keyedDiagnostic(
                "missing return statement", code: "javac:compiler.err.missing.ret.stmt",
                covering: "int get() {", through: "    }", in: source
            )]
        )
        XCTAssertEqual(actions.map(\.title), [
            "Add return statement", "Split into declaration and assignment", "Replace explicit type with 'var'",
        ])
        XCTAssertEqual(
            apply(actions[0], to: source),
            "class T {\n    int get() {\n        int x = 1;\n        return 0;\n    }\n}\n"
        )
    }

    /// The native `missing-return-statement` finding sits on the closing brace; with no compiler configured it
    /// drives the same fix.
    private func nativeMissingReturn(in source: String) -> Diagnostic {
        let offset = (source as NSString).range(of: "}\n}").location
        let start = JavaNavigationText.position(utf16Offset: offset, in: source)
        let end = JavaNavigationText.position(utf16Offset: offset + 1, in: source)
        return Diagnostic(
            severity: .error, message: "Missing return statement", range: TextRange(start: start, end: end),
            source: "java-inspection", code: JavaInspectionRule.missingReturnStatement.code)
    }

    func testAddReturnOfferedForTheNativeMissingReturnFinding() async throws {
        let provider = try await makeProvider(sources: [])
        let source = "class T {\n    int get() {\n        int x = 1;\n    }\n}\n"
        let actions = await provider.codeActions(
            for: document(source, caretAt: "}\n}"), at: position(of: "}\n}", in: source),
            diagnostics: [nativeMissingReturn(in: source)]
        )
        let fix = try XCTUnwrap(actions.first { $0.title == "Add return statement" })
        XCTAssertEqual(apply(fix, to: source), "class T {\n    int get() {\n        int x = 1;\n        return 0;\n    }\n}\n")
    }

    func testTheNativeFindingAndAStaleJavacErrorOfferTheFixOnce() async throws {
        let provider = try await makeProvider(sources: [])
        let source = "class T {\n    int get() {\n        int x = 1;\n    }\n}\n"
        let javac = keyedDiagnostic(
            "missing return statement", code: "javac:compiler.err.missing.ret.stmt",
            covering: "int get() {", through: "    }", in: source)
        let actions = await provider.codeActions(
            for: document(source, caretAt: "}\n}"), at: position(of: "}\n}", in: source),
            diagnostics: [javac, nativeMissingReturn(in: source)]
        )
        XCTAssertEqual(actions.filter { $0.title == "Add return statement" }.count, 1)
    }

    /// The native `unimplemented-abstract-method` finding is on the class name; its fix implements every missing
    /// method in one edit (javac's message names only the first).
    func testTheNativeUnimplementedFindingImplementsEveryMissingMethodAtOnce() async throws {
        let provider = try await makeProvider(sources: [
            ("java/lang/Object.java", "package java.lang;\npublic class Object { public String toString() { return null; } }"),
            ("Widget.java", "public class Widget {}"),
            ("Processor.java", "public interface Processor { void apply(Widget w); int count(); default String label() { return \"p\"; } }"),
        ])
        let source = "class T implements Processor {\n}\n"
        let name = (source as NSString).range(of: "T implements")
        let start = JavaNavigationText.position(utf16Offset: name.location, in: source)
        let end = JavaNavigationText.position(utf16Offset: name.location + 1, in: source)
        let finding = Diagnostic(
            severity: .error, message: "T is not abstract and does not override 2 abstract methods",
            range: TextRange(start: start, end: end), source: "java-inspection",
            code: JavaInspectionRule.unimplementedAbstractMethod.code)
        let actions = await provider.codeActions(
            for: document(source, caretAt: "T implements"), at: start, diagnostics: [finding])
        let fix = try XCTUnwrap(actions.first { $0.title == "Implement 2 methods" }, "\(actions.map(\.title))")
        XCTAssertEqual(fix.edits.count, 1)
        let result = apply(fix, to: source)
        XCTAssertTrue(result.contains("@Override\n    public void apply(Widget w) {\n    }"), result)
        XCTAssertTrue(result.contains("@Override\n    public int count() {\n        return 0;\n    }"), result)
        XCTAssertFalse(result.contains("label"), "a default method is not an obligation")
        XCTAssertTrue(result.hasSuffix("    }\n}\n"), result)
        // The result is a complete class: nothing is left to implement.
        let fixed = try XCTUnwrap(JavaSyntaxParser().parse(result))
        XCTAssertFalse(fixed.rootNode.hasError, result)
    }

    /// A stub whose signature names a class from another package needs that class imported, or the result does not
    /// compile (the audit's `Incomplete implements WidgetProcessor` wrote `Widget` with no import).
    func testImplementingMethodsImportsTheTypesTheirSignaturesName() async throws {
        let provider = try await makeProvider(sources: [
            ("java/lang/Object.java", "package java.lang;\npublic class Object {}"),
            ("api/Widget.java", "package api;\npublic class Widget {}"),
            ("api/Result.java", "package api;\npublic class Result<T> {}"),
            ("api/Processor.java", "package api;\nimport java.util.List;\npublic interface Processor { Result<Widget> apply(Widget w); }"),
            ("java/util/List.java", "package java.util;\npublic interface List<E> {}"),
        ])
        let source = "package app;\n\nimport api.Processor;\n\nclass T implements Processor {\n}\n"
        let name = (source as NSString).range(of: "T implements")
        let start = JavaNavigationText.position(utf16Offset: name.location, in: source)
        let end = JavaNavigationText.position(utf16Offset: name.location + 1, in: source)
        let finding = Diagnostic(
            severity: .error, message: "T is not abstract", range: TextRange(start: start, end: end),
            source: "java-inspection", code: JavaInspectionRule.unimplementedAbstractMethod.code)
        let actions = await provider.codeActions(for: document(source, caretAt: "T implements"), at: start, diagnostics: [finding])
        let fix = try XCTUnwrap(actions.first { $0.title == "Implement methods" }, "\(actions.map(\.title))")
        let result = apply(fix, to: source)
        XCTAssertTrue(result.contains("import api.Processor;"), result)
        XCTAssertTrue(result.contains("import api.Result;"), result)
        XCTAssertTrue(result.contains("import api.Widget;"), result)
        XCTAssertEqual(result.components(separatedBy: "import api.Widget;").count, 2, "imported once: \(result)")
        XCTAssertTrue(result.contains("public Result<Widget> apply(Widget w) {"), result)
    }

    private func apply(_ action: CodeAction, to source: String) -> String {
        var result = source as NSString
        for edit in action.edits.sorted(by: { $0.range.start.utf16Offset > $1.range.start.utf16Offset }) {
            let range = NSRange(
                location: edit.range.start.utf16Offset, length: edit.range.end.utf16Offset - edit.range.start.utf16Offset
            )
            result = result.replacingCharacters(in: range, with: edit.replacement) as NSString
        }
        return result as String
    }
}
