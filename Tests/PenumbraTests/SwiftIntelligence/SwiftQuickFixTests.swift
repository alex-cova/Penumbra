import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest

/// ⌥↩ fixes. `‸` is the caret; a diagnostic with `error` sits on the name there.
final class SwiftQuickFixTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swift-quick-fix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func actions(
        _ marked: String, error: String? = nil, others: [String: String] = [:]
    ) async throws -> (actions: [CodeAction], text: String) {
        let caret = (marked as NSString).range(of: "‸").location
        let text = marked.replacingOccurrences(of: "‸", with: "")
        for (name, content) in others.merging(["Main.swift": text], uniquingKeysWith: { $1 }) {
            try content.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let index = SwiftIndex()
        await index.setRoot(root)
        let lines = (text as NSString).substring(to: caret).components(separatedBy: "\n")
        let position = TextPosition(line: lines.count - 1, column: lines.last!.utf16.count, utf16Offset: caret)
        let range = TextRange(start: position, end: position)
        let document = Document(
            url: root.appendingPathComponent("Main.swift"), displayName: "Main.swift",
            contentSnapshot: TextSnapshot(version: 1, text: text), selection: Selection(range: range),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
            languageIdentifier: "swift")
        let diagnostics = error.map { [Diagnostic(severity: .error, message: $0, range: range, source: "test")] } ?? []
        let found = await SwiftCodeActionProvider(index: index)
            .codeActions(for: document, at: position, diagnostics: diagnostics)
        return (found.filter { $0.kind == "quickfix" }, text)
    }

    private func apply(_ edits: [TextEdit], to text: String) -> String {
        var result = text as NSString
        for edit in edits.sorted(by: { $0.range.start.utf16Offset > $1.range.start.utf16Offset }) {
            let range = NSRange(
                location: edit.range.start.utf16Offset,
                length: edit.range.end.utf16Offset - edit.range.start.utf16Offset)
            result = result.replacingCharacters(in: range, with: edit.replacement) as NSString
        }
        return result as String
    }

    fileprivate func fixed(_ title: String, _ marked: String, error: String? = nil) async throws -> String {
        let found = try await actions(marked, error: error)
        let action = try XCTUnwrap(found.actions.first { $0.title == title }, "\(found.actions.map(\.title))")
        return apply(action.edits, to: found.text)
    }

    func testImportsTheFrameworkOfAnUnknownNameOnlyWhenItIsReported() async throws {
        let text = try await fixed("Import 'Foundation'", "let home = ‸URL(string: \"x\")\n", error: "cannot find 'URL' in scope")
        XCTAssertEqual(text, "import Foundation\nlet home = URL(string: \"x\")\n")
        let silent = try await actions("let home = ‸URL(string: \"x\")\n")
        XCTAssertTrue(silent.actions.isEmpty)
    }

    func testCreatesAMethodFromTheCallsArguments() async throws {
        let text = try await fixed(
            "Create method 'greet' in 'Greeter'",
            "struct Greeter {\n}\nfunc use(name: String) {\n    let g = Greeter()\n    g.‸greet(name, times: 2)\n}\n",
            error: "value of type 'Greeter' has no member 'greet'")
        XCTAssertTrue(text.hasPrefix("struct Greeter {\n    func greet(_ name: String, times: Int) {\n    }\n}\n"), text)
    }

    func testCreatesAFunctionWithTheReturnTypeAskedFor() async throws {
        let text = try await fixed(
            "Create function 'total'", "func use() {\n    let sum: Int = ‸total()\n}\n",
            error: "cannot find 'total' in scope")
        XCTAssertTrue(text.hasSuffix("\n\nfunc total() -> Int {\n    fatalError(\"Not implemented\")\n}\n"), text)
    }

    func testCreatesAPropertyInAnotherFileThroughThePreview() async throws {
        let found = try await actions(
            "func use(box: Box) {\n    box.‸label = \"x\"\n}\n", error: "value of type 'Box' has no member 'label'",
            others: ["Box.swift": "struct Box {\n    var id = 1\n}\n"])
        let action = try XCTUnwrap(found.actions.first { $0.title == "Create property 'label' in 'Box'" })
        XCTAssertTrue(action.edits.isEmpty)
        let entry = try XCTUnwrap(action.workspacePlan?.entries.first)
        XCTAssertEqual(entry.url.lastPathComponent, "Box.swift")
        XCTAssertEqual(entry.newText, "\n    var label: String = \"\"\n")
    }

    func testAddsTheRequirementsAProtocolStillNeeds() async throws {
        let text = try await fixed(
            "Add stubs for 'Shape', 'Named'",
            """
            protocol Named {
                var name: String { get set }
            }
            protocol Shape: Named {
                var sides: Int { get }
                func area(scale: Double) -> Double
                func done()
                func optional()
            }
            extension Shape {
                func optional() {}
            }
            struct Square: ‸Shape {
                func done() {}
            }

            """)
        XCTAssertTrue(text.hasSuffix("""
        struct Square: Shape {
            func done() {}

            var sides: Int {
                fatalError("Not implemented")
            }

            func area(scale: Double) -> Double {
                fatalError("Not implemented")
            }

            var name: String {
                get { fatalError("Not implemented") }
                set { fatalError("Not implemented") }
            }
        }

        """), text)
    }
}

extension SwiftQuickFixTests {
    func testStubsKeepStaticAndMarkAClassInitializerRequired() async throws {
        let text = try await fixed(
            "Add stubs for 'Makes'",
            "protocol Makes {\n    static func make() -> Self\n    init(sides: Int)\n}\nfinal class Square: ‸Makes {\n}\n")
        XCTAssertTrue(text.contains("    static func make() -> Self {\n"), text)
        XCTAssertTrue(text.contains("    required init(sides: Int) {\n"), text)
    }
}
