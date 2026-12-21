import XCTest
@testable import Penumbra

@MainActor
final class EnterScanTests: XCTestCase {
    private static let fragments = [
        "class A {\n", "    void f(int a,\n", "        int b) {\n", "if (x)\n", "else if (y) {\n", "else\n", "do\n", "for (;;)\n",
        "}\n", "};\n", "return a +\n", "x = {1,\n", "enum E { A,\n", "case 1:\n", "default:\n", "foo::bar", "\"a{b\"", "'{'", "// if {\n",
        "/* {\n */", "\"\"\"\n{\n\"\"\"", "é中😀", "->", ">>>=", "a ? b :\n", ";\n", "\t", "(", ")", "[", "]", ".x()\n", "ifx dont enumerate", "@Override\n",
    ]

    func testTheScannerAgreesWithItsReferenceOnRandomCode() {
        var random = FuzzRandom(seed: 7)
        let provider = CStyleLineIndentProvider(behavior: .java, normalIndent: "    ", continuationIndent: "        ")
        let reference = ReferenceCStyleLineIndentProvider(behavior: .java, normalIndent: "    ", continuationIndent: "        ")
        var indents = Set<String?>()
        for _ in 0 ..< 20_000 {
            let text = (0 ..< Int(random.next() % 24)).map { _ in Self.fragments[Int(random.next() % UInt64(Self.fragments.count))] }.joined()
            let after = ["", "}", " ) x", "foo"][Int(random.next() % 4)]
            let truncated = random.next() % 4 == 0
            let expected = reference.indent(textBefore: text, textAfter: after, isTruncated: truncated)
            indents.insert(expected)
            guard provider.indent(unitsBefore: Array(text.utf16), textAfter: after, isTruncated: truncated) == expected else {
                return XCTFail("differs for \(text.debugDescription), after \(after)")
            }
        }
        XCTAssertGreaterThan(indents.count, 5, "the corpus reaches different answers")
    }

    /// Enter at every caret at once gives what Enter at each caret alone, last one first, gives.
    func testEnterAtManyCaretsMatchesOneCaretAtATime() {
        // Past one cache block, with several carets on a line and inside brackets.
        let block = "class A {\n    void f(int a, int b) {\n        if (a > b) { g(a, b); }\n        x = a + b;\n    }\n}\n"
        let text = String(repeating: block, count: 1_200)
        XCTAssertGreaterThan(text.utf16.count, 65_536 + 8_192)
        for seed in 1 ... 3 as ClosedRange<UInt64> {
            var random = FuzzRandom(seed: seed)
            let carets = Set((0 ..< 60).map { _ in Int(random.next() % UInt64(text.utf16.count)) }
                + (0 ..< 40).map { _ in 70_000 + Int(random.next() % 400) }).sorted()
            func view() -> TextView {
                let view = makeFocusedTextView(text: "")
                view.setState(TextViewState(text: text, language: .java))
                return view
            }
            let together = view()
            together.selectedRanges = carets.map { NSRange(location: $0, length: 0) }
            together.insertText("\n")
            let single = view()
            for caret in carets.reversed() {
                single.selectedRange = NSRange(location: caret, length: 0)
                single.insertText("\n")
            }
            XCTAssertTrue(together.text == single.text, "seed \(seed)")
            together.undoManager?.undo()
            XCTAssertTrue(together.text == text, "undo, seed \(seed)")
        }
    }

    func testAnEditDropsWhatItReachesFromTheScannedText() {
        let stringView = StringView(string: "abcdef")
        let cache = EnterScanCache()
        XCTAssertEqual(cache.units(in: NSRange(location: 1, length: 5), of: stringView), Array("bcdef".utf16))
        cache.textWillChange(from: 3)
        stringView.replaceText(in: NSRange(location: 3, length: 1), with: "X")
        XCTAssertEqual(cache.units(in: NSRange(location: 0, length: 5), of: stringView), Array("abcXe".utf16))
    }
}
