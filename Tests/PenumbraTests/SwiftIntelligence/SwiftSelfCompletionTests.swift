import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest

/// `self`, `super` and `Self` as receivers, typed with and without the start of a name.
final class SwiftSelfCompletionTests: XCTestCase {
    private let source = """
    class Base {
        func inherited() {}
    }
    struct Box {
        var width: Int = 0
    }
    final class Loader: Base {
        static let shared = Loader()
        var box = Box()
        func load() {
            MARK
        }
    }
    """

    func testSelfListsMembers() async {
        let names = await complete("self.", prefix: "")
        XCTAssertTrue(names.isSuperset(of: ["box", "load()", "inherited()"]) || names.isSuperset(of: ["box", "load", "inherited"]), "\(names)")
    }

    func testSelfWithPrefix() async {
        let names = await complete("self.bo", prefix: "bo")
        XCTAssertTrue(names.contains("box"), "\(names)")
    }

    func testChainThroughSelf() async {
        let names = await complete("self.box.", prefix: "")
        XCTAssertTrue(names.contains("width"), "\(names)")
    }

    func testSuperListsInheritedMembers() async {
        let names = await complete("super.", prefix: "")
        XCTAssertTrue(names.contains { $0.hasPrefix("inherited") }, "\(names)")
        XCTAssertFalse(names.contains("box"), "\(names)")
    }

    func testCapitalSelfListsStaticMembers() async {
        let names = await complete("Self.", prefix: "")
        XCTAssertTrue(names.contains("shared"), "\(names)")
        XCTAssertFalse(names.contains("box"), "\(names)")
    }

    private func complete(_ typed: String, prefix: String) async -> Set<String> {
        let text = source.replacingOccurrences(of: "MARK", with: typed)
        let ns = text as NSString
        let caret = NSMaxRange(ns.range(of: typed))
        let end = CompletionCorpusRunner.position(in: text, utf16Offset: caret)
        let start = CompletionCorpusRunner.position(in: text, utf16Offset: caret - prefix.utf16.count)
        let document = Document(
            url: URL(fileURLWithPath: "/tmp/SelfCompletion.swift"),
            displayName: "SelfCompletion.swift",
            contentSnapshot: TextSnapshot(version: 1, text: text),
            selection: Selection(range: TextRange(start: end, end: end)),
            cursor: Cursor(position: end),
            viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
            languageIdentifier: "swift"
        )
        let items = await SwiftCompletionProvider(index: SwiftIndex()).provide(context: CompletionContext(
            document: document,
            cursor: Cursor(position: end),
            trigger: .keystroke(prefix.isEmpty ? "." : prefix),
            prefix: prefix,
            range: TextRange(start: start, end: end)
        ))
        return Set(items.map(\.label))
    }
}
