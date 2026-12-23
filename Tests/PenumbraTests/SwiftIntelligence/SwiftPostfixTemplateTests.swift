import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest

final class SwiftPostfixTemplateTests: XCTestCase {
    /// Completion at `‸`, with what is before it from the last dot typed as the prefix.
    private func items(_ marked: String, filter: CompletionContext.Filter = .templates) async -> [CompletionItem] {
        let caret = (marked as NSString).range(of: "‸").location
        let text = marked.replacingOccurrences(of: "‸", with: "")
        let before = (text as NSString).substring(to: caret)
        let prefix = String(before.reversed().prefix { $0.isLetter }.reversed())
        let end = position(text, caret)
        let start = position(text, caret - prefix.utf16.count)
        let document = Document(
            url: URL(fileURLWithPath: "/tmp/Postfix.swift"), displayName: "Postfix.swift",
            contentSnapshot: TextSnapshot(version: 1, text: text),
            selection: Selection(range: TextRange(start: end, end: end)), cursor: Cursor(position: end),
            viewport: Viewport(x: 0, y: 0, width: 800, height: 600), languageIdentifier: "swift")
        return await SwiftCompletionProvider(index: SwiftIndex()).provide(context: CompletionContext(
            document: document, cursor: Cursor(position: end), trigger: .manual, prefix: prefix,
            range: TextRange(start: start, end: end), filter: filter))
    }

    private func position(_ text: String, _ offset: Int) -> TextPosition {
        let lines = (text as NSString).substring(to: offset).components(separatedBy: "\n")
        return TextPosition(line: lines.count - 1, column: lines.last!.utf16.count, utf16Offset: offset)
    }

    /// The text after accepting `key`: the expression removed and the snippet in its place.
    private func expanding(_ key: String, _ marked: String) async -> String? {
        guard let item = await items(marked).first(where: { $0.label == key && $0.kind == .snippet }),
              let edit = item.additionalEdits.first else { return nil }
        let text = marked.replacingOccurrences(of: "‸", with: "") as NSString
        return text.substring(to: edit.range.start.utf16Offset) + item.insertText
    }

    func testStatementTemplatesReplaceTheExpression() async {
        let condition = await expanding("if", "func f(ready: Bool) {\n    ready.if‸")
        XCTAssertEqual(condition, "func f(ready: Bool) {\n    if ready {\n        $0\n    }")
        let binding = await expanding("guardlet", "func f() {\n    store.makeUser(1).guardlet‸")
        XCTAssertEqual(
            binding, "func f() {\n    guard let ${1:user} = store.makeUser(1) else {\n        ${0:return}\n    }")
        let loop = await expanding("for", "func f() {\n    model.items.for‸")
        XCTAssertEqual(loop, "func f() {\n    for ${1:item} in model.items {\n        $0\n    }")
    }

    func testTryIsKeptAndDollarsAreEscaped() async {
        let loaded = await expanding("let", "func f() throws {\n    try load().let‸")
        XCTAssertEqual(loaded, "func f() throws {\n    let ${1:value} = try load()$0")
        let closure = await expanding("return", "func f() {\n    items.map { $0.id }.return‸")
        XCTAssertEqual(closure, "func f() {\n    return items.map { $$0.id }$0")
    }

    func testAnExpressionInsideAStatementGetsOnlyExpressionTemplates() async {
        let keys = await items("func f() {\n    let x = flag.n‸").map(\.label)
        XCTAssertTrue(keys.contains("not"))
        XCTAssertFalse(keys.contains("if"))
    }

    func testTemplatesAreNotOfferedInStringsOrForABareDot() async {
        let inString = await items("let s = \"a.if‸\"")
        XCTAssertTrue(inString.isEmpty)
        let bare = await items("func f(flag: Bool) {\n    flag.‸", filter: .all)
        XCTAssertFalse(bare.contains { $0.kind == .snippet })
    }

    func testTemplateListAtStatementLevelIsTheLiveTemplates() async {
        let labels = await items("func f() {\n    ‸").map(\.label)
        XCTAssertTrue(labels.contains("guard let"))
        XCTAssertTrue(labels.contains("preview"))
        XCTAssertFalse(labels.contains("return"))
    }
}
