import AppKit
import TestTreeSitterLanguages
import XCTest
@testable import Penumbra

final class BlockCommentServiceTests: XCTestCase {
    private func toggle(_ text: String, _ selections: [NSRange],
                        delimiters: BlockCommentDelimiters = .cStyle) -> (text: String, selections: [NSRange])? {
        let ns = text as NSString
        let service = BlockCommentService(delimiters: delimiters, documentLength: ns.length) { range in
            guard range.location >= 0, range.upperBound <= ns.length else { return nil }
            return ns.substring(with: range)
        }
        guard let result = service.toggle(selections) else { return nil }
        let output = NSMutableString(string: text)
        for edit in result.edits.reversed() {
            output.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        return (output as String, result.selections)
    }

    private func caret(_ location: Int) -> NSRange { NSRange(location: location, length: 0) }

    func testWrapsASelectionAndKeepsItSelected() {
        let result = toggle("let x = 1", [NSRange(location: 4, length: 1)])
        XCTAssertEqual(result?.text, "let /* x */ = 1")
        XCTAssertEqual(result?.selections, [NSRange(location: 7, length: 1)])
    }

    func testUnwrapsWhenTheSelectionIsTheComment() {
        let result = toggle("a /* b */ c", [NSRange(location: 2, length: 7)])
        XCTAssertEqual(result?.text, "a b c")
        XCTAssertEqual(result?.selections, [NSRange(location: 2, length: 1)])
    }

    func testUnwrapsWhenTheSelectionIsInsideTheComment() {
        let result = toggle("a /* b */ c", [NSRange(location: 5, length: 1)])
        XCTAssertEqual(result?.text, "a b c")
        XCTAssertEqual(result?.selections, [NSRange(location: 2, length: 1)])
    }

    func testUnwrapsWhenTheCaretIsInsideTheComment() {
        let result = toggle("a /* b */ c", [caret(6)])
        XCTAssertEqual(result?.text, "a b c")
        XCTAssertEqual(result?.selections, [caret(3)])
    }

    func testWrapsTheCaretLineContentAndKeepsIndent() {
        let result = toggle("  foo(bar);", [caret(5)])
        XCTAssertEqual(result?.text, "  /* foo(bar); */")
        XCTAssertEqual(result?.selections, [caret(8)])
    }

    func testCaretInLeadingWhitespaceStaysPut() {
        let result = toggle("    foo", [caret(2)])
        XCTAssertEqual(result?.text, "    /* foo */")
        XCTAssertEqual(result?.selections, [caret(2)])
    }

    func testBlankLineGetsAnEmptyCommentWithTheCaretInside() {
        let result = toggle("", [caret(0)])
        XCTAssertEqual(result?.text, "/*  */")
        XCTAssertEqual(result?.selections, [caret(3)])
    }

    func testDelimitersWithoutSpacesUnwrapCleanly() {
        XCTAssertEqual(toggle("/*x*/", [caret(3)])?.text, "x")
        XCTAssertEqual(toggle("/**/", [caret(2)])?.text, "")
    }

    func testRefusesToWrapTextThatAlreadyContainsTheClosingDelimiter() {
        XCTAssertNil(toggle("a */ b", [NSRange(location: 0, length: 6)]))
        XCTAssertNil(toggle("/* a */ b", [caret(8)]), "The line holds a closed comment, so wrapping would nest")
    }

    func testTwoAdjacentCommentsAreNotTreatedAsOne() {
        XCTAssertNil(toggle("/* a */ /* b */", [NSRange(location: 0, length: 15)]))
    }

    func testCaretAfterAClosedCommentIsNotInsideIt() {
        // The comment before the caret ended, so the caret's line is wrapped, not unwrapped.
        let result = toggle("x\n/* a */ b", [caret(1)])
        XCTAssertEqual(result?.text, "/* x */\n/* a */ b")
    }

    func testEveryCaretGetsItsOwnComment() {
        let result = toggle("one\ntwo", [caret(1), caret(5)])
        XCTAssertEqual(result?.text, "/* one */\n/* two */")
        XCTAssertEqual(result?.selections, [caret(4), caret(14)])
    }

    func testTwoCaretsOnTheSameLineWrapItOnce() {
        let result = toggle("foo bar", [caret(1), caret(5)])
        XCTAssertEqual(result?.text, "/* foo bar */")
    }

    func testTwoCaretsInTheSameCommentUnwrapItOnce() {
        let result = toggle("/* a b */", [caret(4), caret(6)])
        XCTAssertEqual(result?.text, "a b")
    }

    func testHTMLDelimiters() {
        let result = toggle("<p>hi</p>", [caret(3)], delimiters: .html)
        XCTAssertEqual(result?.text, "<!-- <p>hi</p> -->")
        XCTAssertEqual(toggle("<!-- <p>hi</p> -->", [caret(8)], delimiters: .html)?.text, "<p>hi</p>")
    }

    func testTogglingTwiceRestoresTheText() {
        let original = "let x = compute(a, b)"
        let once = toggle(original, [NSRange(location: 8, length: 13)])
        let twice = once.flatMap { toggle($0.text, $0.selections) }
        XCTAssertEqual(twice?.text, original)
        XCTAssertEqual(twice?.selections, [NSRange(location: 8, length: 13)])
    }

    func testAMultilineSelectionWrapsAsOneComment() {
        let result = toggle("a\nb\nc", [NSRange(location: 0, length: 5)])
        XCTAssertEqual(result?.text, "/* a\nb\nc */")
    }
}

@MainActor
final class BlockCommentTextViewTests: XCTestCase {
    private func makeTextView(_ text: String, delimiters: BlockCommentDelimiters? = .cStyle) -> TextView {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.isEditable = true
        textView.isSelectable = true
        window.contentView = textView
        window.makeKeyAndOrderFront(nil)
        let language = TreeSitterLanguage(tree_sitter_javascript(), lineCommentPrefix: "//",
                                          blockCommentDelimiters: delimiters)
        textView.setState(TextViewState(text: text, theme: DefaultTheme(), language: language))
        textView.layoutIfNeeded()
        XCTAssertTrue(textView.focusTextInput())
        return textView
    }

    func testWrapsTheSelectionInTheView() {
        let textView = makeTextView("let x = 1")
        textView.selectedRange = NSRange(location: 4, length: 1)

        textView.toggleBlockComment()

        XCTAssertEqual(textView.text, "let /* x */ = 1")
        XCTAssertEqual(textView.selectedRange, NSRange(location: 7, length: 1))
    }

    func testIsOneUndoStepAcrossCarets() {
        let textView = makeTextView("one\ntwo")
        textView.selectedRanges = [NSRange(location: 1, length: 0), NSRange(location: 5, length: 0)]

        textView.toggleBlockComment()
        XCTAssertEqual(textView.text, "/* one */\n/* two */")

        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, "one\ntwo")
    }

    func testDoesNothingWithoutBlockCommentSyntax() {
        let textView = makeTextView("let x = 1", delimiters: nil)
        textView.selectedRange = NSRange(location: 4, length: 1)

        textView.toggleBlockComment()

        XCTAssertEqual(textView.text, "let x = 1")
    }

    func testOptionCommandSlashRoutesToItUnderTheIntelliJKeymap() {
        let textView = makeTextView("let x = 1")
        textView.keymap = .intelliJ
        textView.selectedRange = NSRange(location: 4, length: 1)

        send(keyEvent(keyCode: 0x2C, characters: "/", flags: [.command, .option]), to: textView)

        XCTAssertEqual(textView.text, "let /* x */ = 1")
    }

    func testLineCommentStillWorksAlongsideIt() {
        let textView = makeTextView("let x = 1")
        textView.selectedRange = NSRange(location: 0, length: 0)

        textView.toggleComment()

        XCTAssertEqual(textView.text, "// let x = 1")
    }
}

/// Delimiters inside string literals are not comment delimiters (audit:
/// `docs/audit/core-editor/evidence/block-comment-string-fixture.swift`, which removed the contents of
/// both strings). Checked through the syntax tree and through the line scan used without one.
final class BlockCommentStringLiteralTests: XCTestCase {
    private func makeTextView(_ text: String) -> TextView {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.isEditable = true
        textView.isSelectable = true
        window.contentView = textView
        window.makeKeyAndOrderFront(nil)
        let language = TreeSitterLanguage(tree_sitter_javascript(), lineCommentPrefix: "//", blockCommentDelimiters: .cStyle)
        textView.setState(TextViewState(text: text, theme: DefaultTheme(), language: language))
        textView.layoutIfNeeded()
        XCTAssertTrue(textView.focusTextInput())
        return textView
    }

    private func lexicalToggle(_ text: String, _ selections: [NSRange]) -> String? {
        let ns = text as NSString
        let service = BlockCommentService(
            delimiters: .cStyle,
            documentLength: ns.length,
            context: { location in
                let lineStart = ns.lineRange(for: NSRange(location: location, length: 0)).location
                return TextInputView.lexicalDelimiterContext(
                    lineBefore: ns.substring(with: NSRange(location: lineStart, length: location - lineStart))
                )
            },
            substring: { range in
                guard range.location >= 0, range.upperBound <= ns.length else { return nil }
                return ns.substring(with: range)
            }
        )
        guard let result = service.toggle(selections) else { return nil }
        let output = NSMutableString(string: text)
        for edit in result.edits.reversed() { output.replaceCharacters(in: edit.range, with: edit.replacement) }
        return output as String
    }

    private let auditText = "const open = \"/*\";\nlet x = 1;\nconst close = \"*/\";\n"

    func testTheAuditFixtureCommentsTheLineAndLeavesBothStrings() {
        let textView = makeTextView(auditText)
        textView.selectedRange = NSRange(location: (auditText as NSString).range(of: "x = 1").location, length: 0)

        textView.toggleBlockComment()

        XCTAssertEqual(textView.text, "const open = \"/*\";\n/* let x = 1; */\nconst close = \"*/\";\n")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, auditText)
        textView.undoManager?.redo()
        XCTAssertEqual(textView.text, "const open = \"/*\";\n/* let x = 1; */\nconst close = \"*/\";\n")
    }

    func testTheLineScanAgreesWithoutASyntaxTree() {
        let caret = NSRange(location: (auditText as NSString).range(of: "x = 1").location, length: 0)
        XCTAssertEqual(lexicalToggle(auditText, [caret]), "const open = \"/*\";\n/* let x = 1; */\nconst close = \"*/\";\n")
    }

    func testARealCommentNextToStringDelimitersStillUnwraps() {
        let text = "a = \"*/\"; /* body */ b = '/*';"
        let caret = NSRange(location: (text as NSString).range(of: "body").location + 1, length: 0)
        let textView = makeTextView(text)
        textView.selectedRange = caret
        textView.toggleBlockComment()
        XCTAssertEqual(textView.text, "a = \"*/\"; body b = '/*';")
        XCTAssertEqual(lexicalToggle(text, [caret]), "a = \"*/\"; body b = '/*';")
    }

    func testACloseInsideAStringInsideTheCommentRangeIsNotTheClose() {
        // The `*/` in the string after the comment must not be taken for the comment's end when the
        // comment's own close is farther: here the comment closes on the next line.
        let text = "/* start\nstill */ s = \"*/\";"
        let caret = NSRange(location: 3, length: 0)
        let textView = makeTextView(text)
        textView.selectedRange = caret
        textView.toggleBlockComment()
        XCTAssertEqual(textView.text, "start\nstill s = \"*/\";")
    }

    func testTemplateLiteralsAndEscapedQuotesAreLiterals() {
        XCTAssertEqual(TextInputView.lexicalDelimiterContext(lineBefore: "x = `a "), .literal)
        XCTAssertEqual(TextInputView.lexicalDelimiterContext(lineBefore: "x = \"a \\\" b "), .literal)
        XCTAssertEqual(TextInputView.lexicalDelimiterContext(lineBefore: "x = \"done\"; "), .code)
        XCTAssertEqual(TextInputView.lexicalDelimiterContext(lineBefore: "x = 1; /* open "), .comment)
        XCTAssertEqual(TextInputView.lexicalDelimiterContext(lineBefore: "x = 1; // "), .comment)
        XCTAssertEqual(TextInputView.delimiterContext(forNodeType: "string_fragment"), .literal)
        XCTAssertEqual(TextInputView.delimiterContext(forNodeType: "template_string"), .literal)
        XCTAssertEqual(TextInputView.delimiterContext(forNodeType: "comment"), .comment)
        XCTAssertEqual(TextInputView.delimiterContext(forNodeType: "identifier"), .code)
    }

    func testCaretsOnStringLinesAndInsideACommentAreOneUndoStep() {
        let text = "s = \"/*\";\n/* c */\nt = \"*/\";"
        let textView = makeTextView(text)
        let ns = text as NSString
        textView.selectedRanges = [
            NSRange(location: ns.range(of: "s =").location, length: 0),
            NSRange(location: ns.range(of: " c ").location + 1, length: 0),
        ]
        textView.toggleBlockComment()
        XCTAssertEqual(textView.text, "/* s = \"/*\"; */\nc\nt = \"*/\";")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.text, text)
    }

    func testAStringFullOfDelimitersStaysBounded() {
        let noise = String(repeating: "\"/*\" ", count: 200)
        let text = noise + "\nlet y = 2;\n" + String(repeating: "\"*/\" ", count: 200)
        let caret = NSRange(location: (text as NSString).range(of: "y = 2").location, length: 0)
        let start = Date()
        let result = lexicalToggle(text, [caret])
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        // After 64 literal candidates the scan gives up on finding a comment and comments the line.
        XCTAssertEqual(result, noise + "\n/* let y = 2; */\n" + String(repeating: "\"*/\" ", count: 200))
    }
}
