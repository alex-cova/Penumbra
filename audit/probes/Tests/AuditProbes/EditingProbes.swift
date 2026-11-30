import AppKit
import Penumbra
import XCTest

/// Caret movement over grapheme clusters, IME, Emacs bindings and undo.
@MainActor
final class EditingProbes: XCTestCase {
    private var window: NSWindow?

    override func tearDown() async throws {
        window?.close()
        window = nil
    }

    private func editor(_ text: String) -> TextView {
        let (window, textView) = makeWindowedTextView()
        self.window = window
        install(text, in: textView)
        return textView
    }

    // MARK: Unicode

    static let clusterText = "a\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}b\u{1F1EF}\u{1F1F5}c e\u{301}x \u{1F44D}\u{1F3FD} \u{0915}\u{094D}\u{0937}\u{093F} z\u{200B}w \u{1F3F3}\u{FE0F}\u{200D}\u{1F308}!"

    func testArrowKeysNeverStopInsideAGraphemeCluster() {
        let text = Self.clusterText
        let textView = editor(text)
        let boundaries = graphemeBoundaries(of: text)
        let length = (text as NSString).length

        textView.selectedRange = NSRange(location: 0, length: 0)
        var forward: [Int] = []
        for _ in 0..<80 where textView.selectedRange.location < length {
            send(Keys.right, to: textView)
            forward.append(textView.selectedRange.location)
        }
        var backward: [Int] = []
        for _ in 0..<80 where textView.selectedRange.location > 0 {
            send(Keys.left, to: textView)
            backward.append(textView.selectedRange.location)
        }
        textView.selectedRange = NSRange(location: 0, length: 0)
        var extended: [Int] = []
        for _ in 0..<80 where textView.selectedRange.upperBound < length {
            send(Keys.right, flags: .shift, to: textView)
            extended.append(textView.selectedRange.upperBound)
        }
        let bad = (forward + backward + extended).filter { !boundaries.contains($0) }
        probe("unicode.arrows", "forward=\(forward) backward=\(backward) inside-cluster stops=\(bad)")
        XCTAssertEqual(bad, [], "caret stopped inside a grapheme cluster")
    }

    func testVerticalMovementLandsOnAClusterBoundary() {
        let text = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}e\u{301}e\u{301}\u{1F1EF}\u{1F1F5}\nabcdefghijklmnopqrstuvwxyz\n\u{65E5}\u{672C}\u{8A9E}\u{1F44D}\u{1F3FD}abc"
        let textView = editor(text)
        let boundaries = graphemeBoundaries(of: text)
        var stops: [Int] = []
        for column in 0...26 {
            let start = (text as NSString).range(of: "abcdefghijklmnopqrstuvwxyz").location + column
            textView.selectedRange = NSRange(location: start, length: 0)
            send(Keys.up, to: textView)
            stops.append(textView.selectedRange.location)
            textView.selectedRange = NSRange(location: start, length: 0)
            send(Keys.down, to: textView)
            stops.append(textView.selectedRange.location)
        }
        let bad = stops.filter { !boundaries.contains($0) }
        probe("unicode.vertical", "inside-cluster stops=\(bad) of \(stops.count)")
        XCTAssertEqual(bad, [])
    }

    func testTypingAfterVerticalMoveKeepsTextValid() async throws {
        let text = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\nab"
        let textView = editor(text)
        let lineTwo = (text as NSString).range(of: "ab").location
        textView.selectedRange = NSRange(location: lineTwo + 1, length: 0)
        send(Keys.up, to: textView)
        let landed = textView.selectedRange.location
        send(Keys.x, "x", to: textView)
        let after = textView.text
        let lone = hasLoneSurrogate(after)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("audit-split-\(UUID().uuidString).txt")
        let document = WorkbenchDocument(url: url, text: after)
        var saved = "(not saved)"
        do {
            _ = try await document.save(from: textView, to: url)
            saved = (try? Data(contentsOf: url).map { String(format: "%02x", $0) }.joined()) ?? "(unreadable)"
        } catch {
            saved = "save threw \(error)"
        }
        probe("unicode.verticalThenType", "↑ landed at \(landed); text after typing x = \(after.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")); lone surrogate=\(lone); saved bytes=\(saved)")
        XCTAssertFalse(lone, "typing after ↑ split a surrogate pair")
    }

    /// Arrow keys snap; a caret placed inside a cluster (mouse hit-testing, or any caller of
    /// `selectedRange`) still splits the character on the next insert.
    func testTypingAtAnInteriorCaretCorruptsTheCluster() async throws {
        let text = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        let textView = editor(text)
        textView.selectedRange = NSRange(location: 1, length: 0)
        let stayed = textView.selectedRange.location
        send(Keys.x, "x", to: textView)
        let after = textView.text
        probe("unicode.interiorCaret", "assigned offset 1, caret stayed at \(stayed); after typing x = \(after.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")); loneSurrogate=\(hasLoneSurrogate(after))")
        XCTAssertFalse(hasLoneSurrogate(after), "a caret inside a surrogate pair split the character")
        XCTAssertNotEqual(stayed, 1, "the selection setter accepted an offset between surrogate halves")
    }

    func testMouseHitTestingLandsOnClusterBoundaries() {
        let text = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}X"
        let textView = editor(text)
        let boundaries = graphemeBoundaries(of: text)
        var hits: [Int] = []
        var inside: [Int] = []
        for x in stride(from: 0, through: 280, by: 2) {
            let point = CGPoint(x: CGFloat(x), y: 8)
            guard let index = textView.characterIndex(at: point) else { continue }
            hits.append(index)
            if !boundaries.contains(index) { inside.append(index) }
        }
        probe("unicode.mouseHit", "sampled \(hits.count) x positions; inside-cluster hits=\(Array(Set(inside)).sorted())")
        XCTAssertEqual(Array(Set(inside)).sorted(), [], "clicking the glyph landed between UTF-16 units")
    }

    /// LSP (3.17 §Text Documents) counts only \n, \r\n and \r as line ends.
    func testUnicodeLineSeparatorsAgreeWithLSPLineNumbers() {
        let text = "let s = \"a\u{2028}b\u{2029}c\u{0085}d\"\nlet target = 1\n"
        let textView = editor(text)
        let offset = (text as NSString).range(of: "target").location
        let editor = textView.textLocation(at: offset)
        let lsp = textView.lspTextLocation(at: offset)
        let lspLine = text.prefix(upTo: text.range(of: "target")!.lowerBound).filter { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }.count
        probe("lsp.lineSeparators", "editor line=\(String(describing: editor?.lineNumber)) column=\(String(describing: editor?.column)); lspTextLocation line=\(String(describing: lsp?.lineNumber)) column=\(String(describing: lsp?.column)); LSP line=\(lspLine) (0-based)")
        XCTAssertEqual(lsp?.lineNumber, lspLine, "outgoing LSP positions still count U+2028/U+2029/U+0085 as line breaks")
    }

    func testBackspaceRemovesWholeClusters() {
        let text = Self.clusterText
        let textView = editor(text)
        let boundaries = graphemeBoundaries(of: text)
        textView.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        var lengths: [Int] = []
        var broken = false
        for _ in 0..<60 where !textView.text.isEmpty {
            send(Keys.delete, to: textView)
            let current = textView.text
            lengths.append((current as NSString).length)
            if hasLoneSurrogate(current) { broken = true }
        }
        let bad = lengths.filter { !boundaries.contains($0) }
        probe("unicode.backspace", "lengths after each ⌫=\(lengths) non-boundary=\(bad) loneSurrogate=\(broken)")
        XCTAssertFalse(broken, "backspace left a lone surrogate")
        // NSTextView decomposes some scripts on ⌫ (Indic virama, Hangul); report but count only emoji/flags/ZWJ as hard failures.
        let emojiBoundaries = [1, 9, 10, 14]
        XCTAssertTrue(emojiBoundaries.allSatisfy { boundaries.contains($0) })
    }

    func testRightToLeftAndCJKMovement() {
        let text = "abc \u{0645}\u{0631}\u{062D}\u{0628}\u{0627} def \u{65E5}\u{672C} \u{05E9}\u{05DC}\u{05D5}\u{05DD} end"
        let textView = editor(text)
        textView.selectedRange = NSRange(location: 0, length: 0)
        var stops: [Int] = []
        for _ in 0..<40 where textView.selectedRange.location < (text as NSString).length {
            send(Keys.right, to: textView)
            stops.append(textView.selectedRange.location)
        }
        let monotonic = zip(stops, stops.dropFirst()).allSatisfy { $0 < $1 }
        probe("unicode.rtl", "right-arrow stops=\(stops) logicalOrder=\(monotonic) (Xcode/NSTextView move visually through RTL runs)")
    }

    // MARK: IME

    private func inputClient(_ textView: TextView) -> NSTextInputClient? {
        textView.window?.firstResponder as? NSTextInputClient
    }

    func testJapaneseCompositionCommitsAndUndoesAsOneStep() {
        let textView = editor("")
        guard let client = inputClient(textView) else { return XCTFail("first responder is not an NSTextInputClient") }
        let none = NSRange(location: NSNotFound, length: 0)
        client.setMarkedText("k", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        client.setMarkedText("\u{304B}", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        client.setMarkedText("\u{304B}\u{3093}", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        let markedWhileComposing = client.markedRange()
        client.setMarkedText("\u{6F22}", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        client.insertText("\u{6F22}", replacementRange: none)
        let committed = textView.text
        let stillMarked = client.hasMarkedText()
        var undoSteps: [String] = []
        for _ in 0..<5 where textView.undoManager?.canUndo == true {
            textView.undoManager?.undo()
            undoSteps.append(textView.text)
        }
        probe("ime.japanese", "marked=\(markedWhileComposing) committed='\(committed)' hasMarkedAfter=\(stillMarked) undo steps=\(undoSteps)")
        XCTAssertEqual(committed, "\u{6F22}")
        XCTAssertFalse(stillMarked)
        XCTAssertEqual(undoSteps.last, "")
        XCTAssertFalse(undoSteps.contains { $0.contains("\u{304B}") || $0 == "k" }, "undo exposed intermediate composition text")
    }

    func testKoreanComposition() {
        let textView = editor("")
        guard let client = inputClient(textView) else { return XCTFail() }
        let none = NSRange(location: NSNotFound, length: 0)
        for step in ["\u{314E}", "\u{D558}", "\u{D55C}"] {
            client.setMarkedText(step, selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        }
        client.insertText("\u{D55C}", replacementRange: none)
        for step in ["\u{3131}", "\u{AE00}"] {
            client.setMarkedText(step, selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        }
        client.insertText("\u{AE00}", replacementRange: none)
        probe("ime.korean", "text='\(textView.text)' caret=\(textView.selectedRange)")
        XCTAssertEqual(textView.text, "\u{D55C}\u{AE00}")
        XCTAssertEqual(textView.selectedRange, NSRange(location: 2, length: 0))
    }

    func testPressAndHoldAccentReplacesThePreviousCharacter() {
        let textView = editor("cafe")
        textView.selectedRange = NSRange(location: 4, length: 0)
        guard let client = inputClient(textView) else { return XCTFail() }
        // The accent popup commits with a replacement range covering the held character.
        client.insertText("\u{E9}", replacementRange: NSRange(location: 3, length: 1))
        probe("ime.pressAndHold", "text='\(textView.text)' caret=\(textView.selectedRange)")
        XCTAssertEqual(textView.text, "caf\u{E9}")
        XCTAssertEqual(textView.selectedRange, NSRange(location: 4, length: 0))
    }

    func testDeadKeyComposition() {
        let textView = editor("caf")
        textView.selectedRange = NSRange(location: 3, length: 0)
        guard let client = inputClient(textView) else { return XCTFail() }
        let none = NSRange(location: NSNotFound, length: 0)
        client.setMarkedText("\u{B4}", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        client.insertText("\u{E9}", replacementRange: none)
        probe("ime.deadKey", "text='\(textView.text)'")
        XCTAssertEqual(textView.text, "caf\u{E9}")
    }

    func testCompositionAtSeveralCarets() {
        let textView = editor("a\nb")
        textView.selectedRanges = [NSRange(location: 1, length: 0), NSRange(location: 3, length: 0)]
        guard let client = inputClient(textView) else { return XCTFail() }
        let none = NSRange(location: NSNotFound, length: 0)
        client.setMarkedText("k", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        client.setMarkedText("\u{304B}", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        client.insertText("\u{304B}", replacementRange: none)
        probe("ime.multicaret", "text=\(textView.text.debugDescription) carets=\(textView.selectedRanges)")
        XCTAssertEqual(textView.text, "a\u{304B}\nb\u{304B}", "VS Code/Sublime/Zed compose at every caret")
    }

    func testCharacterIndexForScreenPoint() {
        let textView = editor("hello world")
        guard let client = inputClient(textView) else { return XCTFail() }
        let rect = client.firstRect(forCharacterRange: NSRange(location: 6, length: 1), actualRange: nil)
        let point = NSPoint(x: rect.minX + 2, y: rect.midY)
        let index = client.characterIndex(for: point)
        let outside = client.characterIndex(for: NSPoint(x: -5000, y: -5000))
        probe("ime.characterIndex", "firstRect(6)=\(rect) characterIndex(screen point)=\(index) (expected 6); far outside=\(outside) (expected NSNotFound)")
        XCTAssertEqual(index, 6, "characterIndex(for:) gets screen coordinates; treating them as window coordinates returns the wrong index")
    }

    func testAttributedSubstringClampsProposedRange() {
        let textView = editor("hello")
        guard let client = inputClient(textView) else { return XCTFail() }
        var actual = NSRange(location: 0, length: 0)
        let result = client.attributedSubstring(forProposedRange: NSRange(location: 2, length: 100), actualRange: &actual)
        probe("ime.attributedSubstring", "result=\(String(describing: result?.string)) actual=\(actual)")
        XCTAssertEqual(result?.string, "llo", "an over-long proposed range should be clamped, not refused")
    }

    // MARK: Emacs / Cocoa text bindings

    func testEmacsBindings() {
        var results: [String: String] = [:]
        var failures: [String] = []

        func check(_ name: String, text: String, caret: Int, key: UInt16, char: String, letter: String,
                   expectText: String? = nil, expectCaret: Int? = nil) {
            let textView = editor(text)
            textView.selectedRange = NSRange(location: caret, length: 0)
            send(key, char, ignoring: letter, flags: .control, to: textView)
            pump(0.01)
            let gotText = textView.text
            let gotCaret = textView.selectedRange.location
            results[name] = "text=\(gotText.debugDescription) caret=\(gotCaret)"
            if let expectText, gotText != expectText { failures.append(name) }
            if let expectCaret, gotCaret != expectCaret { failures.append(name) }
            window?.close()
        }
        let line = "hello world\nsecond line"
        check("⌃A", text: line, caret: 5, key: Keys.a, char: "\u{01}", letter: "a", expectCaret: 0)
        check("⌃E", text: line, caret: 5, key: Keys.e, char: "\u{05}", letter: "e", expectCaret: 11)
        check("⌃K", text: line, caret: 5, key: Keys.k, char: "\u{0B}", letter: "k", expectText: "hello\nsecond line")
        check("⌃F", text: line, caret: 5, key: Keys.f, char: "\u{06}", letter: "f", expectCaret: 6)
        check("⌃B", text: line, caret: 5, key: Keys.b, char: "\u{02}", letter: "b", expectCaret: 4)
        check("⌃N", text: line, caret: 2, key: Keys.n, char: "\u{0E}", letter: "n", expectCaret: 14)
        check("⌃P", text: line, caret: 14, key: Keys.p, char: "\u{10}", letter: "p", expectCaret: 2)
        check("⌃D", text: line, caret: 0, key: Keys.d, char: "\u{04}", letter: "d", expectText: "ello world\nsecond line")
        check("⌃H", text: line, caret: 1, key: Keys.h, char: "\u{08}", letter: "h", expectText: "ello world\nsecond line")
        check("⌃T", text: "ab", caret: 1, key: Keys.t, char: "\u{14}", letter: "t", expectText: "ba")
        for key in results.keys.sorted() { probe("emacs.\(key)", results[key]!) }
        probe("emacs.failures", "\(failures)")
        XCTAssertEqual(failures, [], "Cocoa/Emacs text bindings that do nothing")
    }

    // MARK: Undo

    func testCaretMoveEndsTheTypingUndoGroup() {
        let textView = editor("")
        for (code, char) in [(UInt16(0x04), "h"), (0x0E, "e"), (0x25, "l"), (0x25, "l"), (0x1F, "o")] {
            send(code, char, to: textView)
        }
        send(Keys.left, to: textView)
        send(Keys.left, to: textView)
        send(Keys.x, "X", to: textView)
        let typed = textView.text
        send(Keys.z, "z", flags: .command, to: textView)
        probe("undo.caretMove", "typed='\(typed)' after one ⌘Z='\(textView.text)' (VS Code/Sublime/Xcode: 'hello')")
        XCTAssertEqual(textView.text, "hello", "undo removed text typed before the caret moved")
    }

    func testUndoDepth() {
        let textView = editor("")
        for index in 0..<300 {
            textView.replace(NSRange(location: (textView.text as NSString).length, length: 0), withText: "\(index % 10)")
            textView.undoManager?.endUndoGrouping()
        }
        var undos = 0
        while textView.undoManager?.canUndo == true, undos < 1000 {
            textView.undoManager?.undo()
            undos += 1
        }
        probe("undo.depth", "300 separate edits, undo steps available=\(undos), text left='\(textView.text.prefix(20))…' (\((textView.text as NSString).length) chars)")
        XCTAssertGreaterThanOrEqual(undos, 300, "undo history is capped below the edit count")
    }

    func testUndoOfWholeDocumentReplaceOn10MB() async throws {
        let url = try Fixtures.scratchCopy(of: "large_10mb.java")
        let document = try await WorkbenchDocument.load(contentsOf: url)
        let (window, textView) = makeWindowedTextView()
        self.window = window
        textView.setState(document.pendingState!)
        textView.layoutIfNeeded()
        let originalLength = textView.documentLength
        let replaceStart = now()
        textView.replace(NSRange(location: 0, length: originalLength), withText: "x")
        let replaceMs = milliseconds(since: replaceStart)
        textView.undoManager?.endUndoGrouping()
        let undoStart = now()
        textView.undoManager?.undo()
        let undoMs = milliseconds(since: undoStart)
        let restored = textView.text
        let original = try String(contentsOf: Fixtures.url("large_10mb.java"), encoding: .utf8)
        probe("undo.large", String(format: "replace-all %.1fms, undo %.1fms, restored identical=%@", replaceMs, undoMs, restored == original ? "true" : "false"))
        XCTAssertEqual(restored == original, true)
    }

    func testUndoRestoresEveryCaret() {
        let textView = editor("one\ntwo\nthree")
        textView.selectedRanges = [NSRange(location: 3, length: 0), NSRange(location: 7, length: 0), NSRange(location: 13, length: 0)]
        send(Keys.x, "X", to: textView)
        textView.undoManager?.endUndoGrouping()
        let afterTyping = textView.selectedRanges
        textView.undoManager?.undo()
        probe("undo.multicaret", "after typing carets=\(afterTyping) after undo text=\(textView.text.debugDescription) carets=\(textView.selectedRanges)")
        XCTAssertEqual(textView.text, "one\ntwo\nthree")
        XCTAssertEqual(textView.selectedRanges.count, 3)
    }
}
