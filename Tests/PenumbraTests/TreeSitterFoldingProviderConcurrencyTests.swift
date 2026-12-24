import EditorIntelligence
import TestTreeSitterLanguages
import XCTest
@testable import Penumbra

/// The main thread reports every keystroke to the folding provider while fold scans run on other
/// threads. Both used to write the provider's regions and dirty rows directly, which the thread
/// sanitizer reported as a data race (`Umbra` typing a file with folding on).
///
/// The text itself never changes here, so whatever the edits claimed, the folds after the last
/// reset have to be the ones a new provider finds.
@MainActor
final class TreeSitterFoldingProviderConcurrencyTests: XCTestCase {
    private let functionCount = 300
    /// Kept here because the provider only holds it weakly.
    private var languageMode: TreeSitterInternalLanguageMode?

    private var text: String {
        (0..<functionCount).map { "function f\($0)() {\n  a();\n}\n" }.joined()
    }

    private func makeDocument() -> Document {
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        return Document(
            url: URL(fileURLWithPath: "/proj/t.js"),
            displayName: "t.js",
            contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: TextRange(start: position, end: position)),
            cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: "javascript"
        )
    }

    private func makeLanguageMode() -> TreeSitterInternalLanguageMode {
        let stringView = StringView(string: text)
        let lineManager = LineManager(stringView: stringView)
        lineManager.insert(text as NSString, at: 0)
        let languageMode = TreeSitterInternalLanguageMode(
            language: TreeSitterLanguage(tree_sitter_javascript()).internalLanguage,
            languageProvider: nil,
            stringView: stringView,
            lineManager: lineManager
        )
        languageMode.parse()
        return languageMode
    }

    private func makeProvider() -> TreeSitterFoldingProvider {
        let languageMode = languageMode ?? makeLanguageMode()
        self.languageMode = languageMode
        let provider = TreeSitterFoldingProvider()
        provider.languageMode = languageMode
        return provider
    }

    func testEditsFromOneThreadWhileScansRunOnAnother() async {
        let document = makeDocument()
        let expected = await makeProvider().foldRegions(for: document)
        XCTAssertGreaterThanOrEqual(expected.count, functionCount, "every function has a fold")

        let provider = makeProvider()
        let lineCount = functionCount * 3 + 1
        let scans = Task.detached {
            for _ in 0..<40 { _ = await provider.foldRegions(for: document) }
        }
        for index in 0..<4_000 {
            let row = index % 100
            provider.invalidateForEdit(
                changedRows: row...(row + 1), lineCount: lineCount + index % 3, previousLineCount: lineCount, spliceRow: row
            )
            if index % 700 == 0 { provider.invalidate() }
        }
        await scans.value

        provider.invalidate()
        let folds = await provider.foldRegions(for: document)
        XCTAssertEqual(folds, expected)
    }

    /// Folding switched off for a long time: nothing scans, and the queue becomes one reset instead
    /// of growing. Replayed one by one, these edits would push every fold far down the document.
    func testALongRunOfEditsWithoutAScanBecomesOneReset() async {
        let document = makeDocument()
        let provider = makeProvider()
        let expected = await provider.foldRegions(for: document)
        XCTAssertGreaterThanOrEqual(expected.count, functionCount, "every function has a fold")

        for _ in 0..<50_000 {
            provider.invalidateForEdit(changedRows: 0...0, lineCount: 11, previousLineCount: 10, spliceRow: 0)
        }
        let folds = await provider.foldRegions(for: document)
        XCTAssertEqual(folds, expected)
    }
}
