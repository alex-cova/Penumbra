import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest

/// Member completion where the text states the type in a less direct form.
final class SwiftStatedTypeCompletionTests: XCTestCase {
    private let types = """
    struct Item { var title: String = ""; static let empty = Item() }
    struct Failure: Error { var reason: Int = 0 }
    struct Pile<Element> { var height = 0; static var flat: Pile { Pile() } }
    enum Mode { case idle, busy(count: Int) }
    enum Event { case added(Item), moved(from: Item, to: Item) }

    """

    func testSelfTypedParameter() async {
        await expect("title", "struct Node { var title = 0; func same(as other: Self) { other. } }", after: "other.")
    }

    func testGenericSpecialisationReceiver() async {
        await expect("flat", "func f() { Pile<Int>. }", after: "Pile<Int>.")
    }

    func testEmptyArrayConstructorElement() async {
        await expect("title", "func f() { var all = [Item]()\n for one in all { one. } }", after: "one.")
    }

    func testEmptyArrayConstructorItself() async {
        await expect("append", "func f() { var all = [Item]()\n all. }", after: "all.")
    }

    func testSubscriptedElement() async {
        await expect("title", "func f(all: [Item]) { let one = all[0]\n one. }", after: "one.")
    }

    func testCatchCast() async {
        await expect("reason", "func f() { do {} catch let error as Failure { error. } }", after: "error.")
    }

    func testEnumPayload() async {
        await expect("title", "func f(e: Event) { switch e { case .added(let item): item. \n default: break } }", after: "item.")
    }

    func testLabelledEnumPayload() async {
        await expect("title", "func f(e: Event) { if case .moved(_, let target) = e { target. } }", after: "target.")
    }

    func testImplicitMemberInSingleExpressionProperty() async {
        await expect("idle", "struct S { var mode: Mode { . } }", after: "{ .")
    }

    func testImplicitMemberInSingleExpressionFunction() async {
        await expect("idle", "func f() -> Mode { . }", after: "{ .")
    }

    func testImplicitMemberAssignment() async {
        await expect("idle", "struct S { var mode: Mode = .idle\n mutating func f() { mode = . } }", after: "mode = .", last: true)
    }

    func testImplicitMemberAssignmentWithArguments() async {
        await expect("busy", "struct S { var mode: Mode = .idle\n mutating func f() { mode = .bu(count: 1) } }",
                     after: "mode = .bu", prefix: "bu")
    }

    private func expect(
        _ name: String, _ code: String, after marker: String, prefix: String = "", last: Bool = false,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let text = types + code
        let found = (text as NSString).range(of: marker, options: last ? .backwards : [])
        let caret = NSMaxRange(found)
        let end = CompletionCorpusRunner.position(in: text, utf16Offset: caret)
        let start = CompletionCorpusRunner.position(in: text, utf16Offset: caret - prefix.utf16.count)
        let document = Document(
            url: URL(fileURLWithPath: "/tmp/StatedTypes.swift"),
            displayName: "StatedTypes.swift",
            contentSnapshot: TextSnapshot(version: 1, text: text),
            selection: Selection(range: TextRange(start: end, end: end)),
            cursor: Cursor(position: end),
            viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
            languageIdentifier: "swift"
        )
        let items = await SwiftCompletionProvider(index: SwiftIndex()).provide(context: CompletionContext(
            document: document, cursor: Cursor(position: end),
            trigger: .keystroke(prefix.isEmpty ? "." : prefix), prefix: prefix,
            range: TextRange(start: start, end: end)
        ))
        let labels = items.map(\.label)
        XCTAssertTrue(labels.contains { $0 == name || $0.hasPrefix(name + "(") }, "\(labels.prefix(8))", file: file, line: line)
    }
}
