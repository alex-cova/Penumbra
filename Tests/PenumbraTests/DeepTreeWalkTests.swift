import EditorIntelligence
@testable import Penumbra
import PenumbraLanguages
import XCTest

/// The editor walks syntax trees too, for folding and for its symbol index, and a long method chain nests them deeply.
final class DeepTreeWalkTests: XCTestCase {
    private let source: String = {
        let chain = String(repeating: "\n            .append(1)", count: 5_000)
        return "class Sample {\n    String join() {\n        return new StringBuilder()\(chain)\n            .toString();\n    }\n}\n"
    }()

    func testFoldingADeepFileOffTheMainThread() async throws {
        let stringView = StringView(string: source)
        let lineManager = LineManager(stringView: stringView)
        lineManager.rebuild()
        let mode = TreeSitterInternalLanguageMode(
            language: TreeSitterLanguage.java.internalLanguage, languageProvider: nil, stringView: stringView, lineManager: lineManager
        )
        mode.parse()
        let provider = TreeSitterFoldingProvider()
        provider.languageMode = mode
        let document = document()
        let regions = await Task.detached { await provider.foldRegions(for: document) }.value
        XCTAssertFalse(regions.isEmpty)
    }

    func testTheSymbolIndexReadsADeepFile() async {
        let parser = TreeSitterLanguageParser(language: .java)
        let tree = await parser.parse(document: document())
        XCTAssertTrue(tree.symbols.contains { $0.name == "Sample" })
    }

    private func document() -> Document {
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        return Document(
            url: URL(fileURLWithPath: "/tmp/Sample.java"), displayName: "Sample.java",
            contentSnapshot: TextSnapshot(version: 1, text: source), selection: Selection(range: TextRange(start: position, end: position)),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
            languageIdentifier: "java"
        )
    }
}
