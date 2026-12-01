import XCTest
import EditorIntelligence
@testable import JavaIntelligence

final class JavaFormattingProviderTests: XCTestCase {
    private func document(_ text: String, language: String = "java", url: URL? = nil) -> Document {
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        return Document(
            url: url, displayName: "A.java", contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 10, height: 10),
            languageIdentifier: language
        )
    }

    private func apply(_ edits: [TextEdit], to text: String) -> String {
        var result = text as NSString
        for edit in edits.sorted(by: { $0.range.start.utf16Offset > $1.range.start.utf16Offset }) {
            result = result.replacingCharacters(
                in: NSRange(location: edit.range.start.utf16Offset, length: edit.range.end.utf16Offset - edit.range.start.utf16Offset),
                with: edit.replacement
            ) as NSString
        }
        return result as String
    }

    private func range(of marker: String, in text: String, through end: String? = nil) -> EditorIntelligence.TextRange {
        let ns = text as NSString
        let start = ns.range(of: marker).location
        let stop = end.map { ns.range(of: $0).location + ($0 as NSString).length } ?? start
        return EditorIntelligence.TextRange(
            start: JavaNavigationText.position(utf16Offset: start, in: text),
            end: JavaNavigationText.position(utf16Offset: stop, in: text)
        )
    }

    func testFormatsAWholeJavaDocument() async {
        let provider = JavaFormattingProvider()
        let text = "class A{\nvoid m(){\nint x=1;\n}\n}\n"
        let edits = await provider.formatDocument(document(text))
        XCTAssertEqual(apply(edits, to: text), "class A {\n    void m() {\n        int x = 1;\n    }\n}\n")
    }

    func testAFormattedDocumentNeedsNoEdits() async {
        let provider = JavaFormattingProvider()
        let text = "class A {\n    int x;\n}\n"
        let edits = await provider.formatDocument(document(text))
        XCTAssertTrue(edits.isEmpty)
    }

    func testUsesTheConfiguredIndentUnitEachTime() async {
        let provider = JavaFormattingProvider()
        let text = "class A {\nint x;\n}\n"
        await provider.setIndentUnitProvider { "\t" }
        let tabbed = await provider.formatDocument(document(text))
        XCTAssertEqual(apply(tabbed, to: text), "class A {\n\tint x;\n}\n")
        await provider.setIndentUnitProvider { "  " }
        let two = await provider.formatDocument(document(text))
        XCTAssertEqual(apply(two, to: text), "class A {\n  int x;\n}\n")
    }

    // MARK: - The style of a file

    private let longCall = "class A {\n    void f() {\n        doSomething(alpha, beta, gamma, delta, epsilon);\n    }\n}\n"

    func testTheStyleOfTheFileDecidesItsIndentation() async {
        let provider = JavaFormattingProvider()
        let text = "class A {\nint x;\n}\n"
        await provider.setStyleProvider { url in
            // What the host does with EditorConfig: the file's folder says how it is indented.
            if url?.path.contains("/two/") == true { return FormattingStyle(indentUnit: "  ") }
            if url?.path.contains("/tabs/") == true { return FormattingStyle(indentUnit: "\t") }
            return FormattingStyle()
        }
        let two = await provider.formatDocument(document(text, url: URL(fileURLWithPath: "/proj/two/A.java")))
        XCTAssertEqual(apply(two, to: text), "class A {\n  int x;\n}\n")
        let tabs = await provider.formatDocument(document(text, url: URL(fileURLWithPath: "/proj/tabs/A.java")))
        XCTAssertEqual(apply(tabs, to: text), "class A {\n\tint x;\n}\n")
        let other = await provider.formatDocument(document(text, url: URL(fileURLWithPath: "/proj/other/A.java")))
        XCTAssertEqual(apply(other, to: text), "class A {\n    int x;\n}\n")
        let untitled = await provider.formatDocument(document(text))
        XCTAssertEqual(apply(untitled, to: text), "class A {\n    int x;\n}\n")
    }

    func testTheStyleTakesThePlaceOfTheIndentUnitProviderAndClearingItBringsItBack() async {
        let provider = JavaFormattingProvider()
        let text = "class A {\nint x;\n}\n"
        await provider.setIndentUnitProvider { "\t" }
        await provider.setStyleProvider { _ in FormattingStyle(indentUnit: "  ") }
        let styled = await provider.formatDocument(document(text))
        XCTAssertEqual(apply(styled, to: text), "class A {\n  int x;\n}\n")
        await provider.setStyleProvider(nil)
        let plain = await provider.formatDocument(document(text))
        XCTAssertEqual(apply(plain, to: text), "class A {\n\tint x;\n}\n")
    }

    func testLongLinesWrapOnlyWhenTheStyleHasAColumn() async {
        let provider = JavaFormattingProvider()
        await provider.setStyleProvider { _ in FormattingStyle() }
        let kept = await provider.formatDocument(document(longCall))
        XCTAssertTrue(kept.isEmpty, "no wrap column: every line break stays as written")

        await provider.setStyleProvider { _ in FormattingStyle(wrapColumn: 40) }
        let wrapped = await provider.formatDocument(document(longCall))
        XCTAssertEqual(
            apply(wrapped, to: longCall),
            "class A {\n    void f() {\n        doSomething(alpha, beta, gamma,\n                delta, epsilon);\n    }\n}\n"
        )
        // A second run finds nothing more to do.
        let again = apply(wrapped, to: longCall)
        let second = await provider.formatDocument(document(again))
        XCTAssertTrue(second.isEmpty)

        await provider.setStyleProvider { _ in FormattingStyle(wrapColumn: 40, chopsDownLists: true) }
        let chopped = await provider.formatDocument(document(longCall))
        XCTAssertTrue(apply(chopped, to: longCall).contains("doSomething(\n                alpha,\n                beta,\n"), apply(chopped, to: longCall))
    }

    func testTabWidthDecidesHowWideAnIndentedLineIs() async {
        let provider = JavaFormattingProvider()
        let text = "class A {\n\tvoid f() {\n\t\tdoSomething(alpha, beta, gamma, delta);\n\t}\n}\n"
        // Two tabs are 8 columns wide at 4, 16 at 8: the same 39-character call fits at 50 columns in one and not the other.
        await provider.setStyleProvider { _ in FormattingStyle(indentUnit: "\t", tabWidth: 4, wrapColumn: 50) }
        let narrow = await provider.formatDocument(document(text))
        XCTAssertTrue(narrow.isEmpty, "8 + 39 columns")
        await provider.setStyleProvider { _ in FormattingStyle(indentUnit: "\t", tabWidth: 8, wrapColumn: 50) }
        let wide = await provider.formatDocument(document(text))
        XCTAssertFalse(wide.isEmpty, "16 + 39 columns")
    }

    func testImportsAreOptimizedOnlyWhenTheStyleAsksForIt() async {
        let provider = JavaFormattingProvider()
        let text = "package p;\n\nimport java.util.Map;\nimport java.util.List;\n\nclass A {\n    List<String> names;\n}\n"
        await provider.setStyleProvider { _ in FormattingStyle() }
        let plain = await provider.formatDocument(document(text))
        XCTAssertTrue(plain.isEmpty)
        await provider.setStyleProvider { _ in FormattingStyle(optimizesImports: true) }
        let optimized = await provider.formatDocument(document(text))
        XCTAssertEqual(apply(optimized, to: text), "package p;\n\nimport java.util.List;\n\nclass A {\n    List<String> names;\n}\n")
    }

    func testASelectionIsWrappedAndNothingAroundIt() async {
        let provider = JavaFormattingProvider()
        await provider.setStyleProvider { _ in FormattingStyle(wrapColumn: 40) }
        let text = "class A {\n    void f() {\n        doSomething(alpha, beta, gamma, delta, epsilon);\n        doOther(alpha, beta, gamma, delta, epsilon);\n    }\n}\n"
        let selection = range(of: "doSomething", in: text, through: "epsilon);")
        let edits = await provider.formatSelection(in: document(text), range: selection)
        XCTAssertEqual(
            apply(edits, to: text),
            "class A {\n    void f() {\n        doSomething(alpha, beta, gamma,\n                delta, epsilon);\n        doOther(alpha, beta, gamma, delta, epsilon);\n    }\n}\n"
        )
    }

    func testSelectionFormatsOnlyTheSelectedLinesAndKeepsBlankLines() async {
        let provider = JavaFormattingProvider()
        let text = "class A {\nint a=1;\nint b=2;\n\n\n\nint c=3;\n}\n"
        let selection = range(of: "int b", in: text, through: "int b=2;")
        let edits = await provider.formatSelection(in: document(text), range: selection)
        XCTAssertEqual(apply(edits, to: text), "class A {\nint a=1;\n    int b = 2;\n\n\n\nint c=3;\n}\n")
    }

    func testSelectionEndingAtTheStartOfALineExcludesThatLine() async {
        let provider = JavaFormattingProvider()
        let text = "class A {\nint a=1;\nint b=2;\n}\n"
        let start = (text as NSString).range(of: "int a").location
        let end = (text as NSString).range(of: "int b").location
        let selection = EditorIntelligence.TextRange(
            start: JavaNavigationText.position(utf16Offset: start, in: text),
            end: JavaNavigationText.position(utf16Offset: end, in: text)
        )
        let edits = await provider.formatSelection(in: document(text), range: selection)
        XCTAssertEqual(apply(edits, to: text), "class A {\n    int a = 1;\nint b=2;\n}\n")
    }

    func testFilesThatDoNotParseAreLeftAlone() async {
        let provider = JavaFormattingProvider()
        let text = "class A { void m( { }\n"
        let whole = await provider.formatDocument(document(text))
        XCTAssertTrue(whole.isEmpty)
        let part = await provider.formatSelection(in: document(text), range: range(of: "class", in: text))
        XCTAssertTrue(part.isEmpty)
    }

    func testOnlyJavaDocumentsAreSupported() async {
        let provider = JavaFormattingProvider()
        XCTAssertTrue(provider.supportsFormatting(document("")))
        XCTAssertFalse(provider.supportsFormatting(document("", language: "swift")))
        let other = await provider.formatDocument(document("class A{}", language: "swift"))
        XCTAssertTrue(other.isEmpty)
    }
}
