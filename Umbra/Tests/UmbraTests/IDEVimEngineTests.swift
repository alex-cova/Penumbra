import AppKit
import XCTest

@testable import Umbra

/// Vim mode's interpreter against an in-memory buffer: no window, no text view. Text is written
/// with `|` where the cursor is.
@MainActor
final class IDEVimEngineTests: XCTestCase {
    private func make(_ marked: String) -> (IDEVimEngine, IDEVimStringBuffer) {
        let cursor = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "")
        let buffer = IDEVimStringBuffer(text, cursor: cursor == NSNotFound ? 0 : cursor)
        let engine = IDEVimEngine(buffer: buffer, registers: IDEVimRegisters())
        return (engine, buffer)
    }

    /// Runs `keys` on `marked` and returns the text with `|` at the cursor.
    @discardableResult
    private func run(_ marked: String, _ keys: String) -> String {
        let (engine, buffer) = make(marked)
        engine.feed(keys)
        return render(buffer)
    }

    private func render(_ buffer: IDEVimStringBuffer) -> String {
        let text = buffer.string as NSString
        let cursor = min(buffer.selections.first?.location ?? 0, text.length)
        return text.replacingCharacters(in: NSRange(location: cursor, length: 0), with: "|")
    }

    // MARK: - Motions

    func testCharacterAndLineMotions() {
        XCTAssertEqual(run("|abc\ndef\nghi", "l"), "a|bc\ndef\nghi")
        XCTAssertEqual(run("|abc\ndef\nghi", "lj"), "abc\nd|ef\nghi")
        XCTAssertEqual(run("|abc\ndef\nghi", "j$"), "abc\nde|f\nghi")
        XCTAssertEqual(run("abc\nd|ef\nghi", "0k"), "|abc\ndef\nghi")
        // `l` stops on the last character.
        XCTAssertEqual(run("a|b", "lll"), "a|b")
    }

    func testUpAndDownKeepTheColumnTheCursorWanted() {
        XCTAssertEqual(run("abc|d\nx\nabcd", "jj"), "abcd\nx\nabc|d")
        XCTAssertEqual(run("abc\nxy|z", "$k"), "ab|c\nxyz")
    }

    func testWordMotions() {
        XCTAssertEqual(run("|foo bar.baz qux", "w"), "foo |bar.baz qux")
        XCTAssertEqual(run("|foo bar.baz qux", "ww"), "foo bar|.baz qux")
        XCTAssertEqual(run("|foo bar.baz qux", "www"), "foo bar.|baz qux")
        XCTAssertEqual(run("foo bar.|baz qux", "W"), "foo bar.baz |qux")
        XCTAssertEqual(run("foo bar.baz |qux", "b"), "foo bar.|baz qux")
        XCTAssertEqual(run("foo bar.|baz qux", "B"), "foo |bar.baz qux")
        XCTAssertEqual(run("foo |bar.baz qux", "e"), "foo ba|r.baz qux")
        XCTAssertEqual(run("|a b c d", "3w"), "a b c |d")
    }

    func testDocumentMotions() {
        XCTAssertEqual(run("|a\n  b\nc", "G"), "a\n  b\n|c")
        XCTAssertEqual(run("a\nb\n|c", "gg"), "|a\nb\nc")
        XCTAssertEqual(run("|a\n  b\nc", "2G"), "a\n  |b\nc")
    }

    func testFindCharacterAndRepeat() {
        XCTAssertEqual(run("|a,b,c,d", "f,"), "a|,b,c,d")
        XCTAssertEqual(run("|a,b,c,d", "f,;"), "a,b|,c,d")
        XCTAssertEqual(run("|a,b,c,d", "f,;,"), "a|,b,c,d")
        XCTAssertEqual(run("|a,b,c,d", "2f,"), "a,b|,c,d")
    }

    func testMatchingPair() {
        XCTAssertEqual(run("if |(a(b)) x", "%"), "if (a(b)|) x")
        XCTAssertEqual(run("if (a(b)|) x", "%"), "if |(a(b)) x")
    }

    func testSearchForwardWrapsAround() {
        let (engine, buffer) = make("|foo bar foo baz")
        engine.feed("/foo<CR>")
        XCTAssertEqual(render(buffer), "foo bar |foo baz")
        engine.feed("n")
        XCTAssertEqual(render(buffer), "|foo bar foo baz")
        engine.feed("N")
        XCTAssertEqual(render(buffer), "foo bar |foo baz")
    }

    func testStarSearchesTheWordUnderTheCursor() {
        XCTAssertEqual(run("|foo bar foo", "*"), "foo bar |foo")
    }

    // MARK: - Operators

    func testDeleteWord() {
        XCTAssertEqual(run("foo |bar baz", "dw"), "foo |baz")
        XCTAssertEqual(run("|a b c d", "2dw"), "|c d")
        // On a line's last word `dw` stops at the line's end.
        XCTAssertEqual(run("foo |bar\nbaz", "dw"), "foo| \nbaz")
    }

    func testDeleteCharacters() {
        XCTAssertEqual(run("|abcdef", "3x"), "|def")
        XCTAssertEqual(run("abc|d", "x"), "ab|c")
        XCTAssertEqual(run("|a,b,c", "df,"), "|b,c")
        XCTAssertEqual(run("ab|cdef", "D"), "a|b")
    }

    func testDeleteLines() {
        XCTAssertEqual(run("|one\ntwo\nthree", "dd"), "|two\nthree")
        XCTAssertEqual(run("one\n|two", "dd"), "|one")
        XCTAssertEqual(run("|one\ntwo\nthree", "2dd"), "|three")
        XCTAssertEqual(run("|one\ntwo\nthree", "dj"), "|three")
    }

    func testChangeWordKeepsTheSpaceAfterIt() {
        XCTAssertEqual(run("foo |bar baz", "cwqux<Esc>"), "foo qu|x baz")
        // On a word's last character `cw` changes only that character.
        XCTAssertEqual(run("fo|o bar", "cwx<Esc>"), "fo|x bar")
    }

    func testChangeLineKeepsItsIndent() {
        XCTAssertEqual(run("a\n  |bc\nd", "ccx<Esc>"), "a\n  |x\nd")
    }

    func testYankAndPutLines() {
        XCTAssertEqual(run("|one\ntwo", "ddp"), "two\n|one")
        XCTAssertEqual(run("|a\nb", "yyP"), "|a\na\nb")
        XCTAssertEqual(run("|a\nb", "yy2p"), "a\n|a\na\nb")
    }

    func testYankAndPutCharacters() {
        XCTAssertEqual(run("|foo bar", "ywwP"), "foo foo| bar")
        XCTAssertEqual(run("|ab", "xp"), "b|a")
    }

    func testIndentAndOutdent() {
        XCTAssertEqual(run("|a\nb", ">>"), "    |a\nb")
        XCTAssertEqual(run("|a\nb", "2>>"), "    |a\n    b")
        XCTAssertEqual(run("    |a", "<lt><lt>"), "|a")
    }

    func testCaseOperators() {
        XCTAssertEqual(run("|abc def", "gUiw"), "|ABC def")
        XCTAssertEqual(run("|ABC def", "guu"), "|abc def")
        XCTAssertEqual(run("|abc", "~"), "A|bc")
    }

    func testJoinAndReplaceCharacter() {
        XCTAssertEqual(run("|a\n  b", "J"), "a| b")
        XCTAssertEqual(run("|abc", "rx"), "|xbc")
        XCTAssertEqual(run("|abc", "2rx"), "x|xc")
    }

    func testIncrement() {
        XCTAssertEqual(run("|x = 41;", "<C-a>"), "x = 4|2;")
        XCTAssertEqual(run("|x = 0;", "<C-x>"), "x = -|1;")
    }

    // MARK: - Text objects

    func testWordObjects() {
        XCTAssertEqual(run("foo b|ar baz", "daw"), "foo |baz")
        XCTAssertEqual(run("foo b|ar baz", "ciwx<Esc>"), "foo |x baz")
    }

    func testPairAndQuoteObjects() {
        XCTAssertEqual(run("foo(b|ar, baz)", "di("), "foo(|)")
        XCTAssertEqual(run("foo(b|ar, baz)", "da("), "fo|o")
        XCTAssertEqual(run("say \"he|llo\" now", "ci\"x<Esc>"), "say \"|x\" now")
        XCTAssertEqual(run("a [b {c|} d] e", "di["), "a [|] e")
    }

    func testParagraphObject() {
        XCTAssertEqual(run("|a\nb\n\nc", "dip"), "|\nc")
    }

    // MARK: - Visual mode

    func testVisualCharacterDelete() {
        XCTAssertEqual(run("|hello world", "ved"), "| world")
    }

    func testVisualLineDelete() {
        XCTAssertEqual(run("a\n|b\nc", "Vd"), "a\n|c")
        XCTAssertEqual(run("|a\nb\nc", "Vjd"), "|c")
    }

    func testVisualBlockDelete() {
        XCTAssertEqual(run("|abc\ndef\nghi", "<C-v>jld"), "|c\nf\nghi")
    }

    func testVisualBlockInsertTypesOnEveryRow() {
        XCTAssertEqual(run("|abc\ndef", "<C-v>jI// <Esc>"), "|// abc\n// def")
    }

    func testVisualSelectionFollowsTheMode() {
        let (engine, buffer) = make("|abc\ndef")
        engine.feed("vl")
        XCTAssertEqual(engine.mode, .visual(.character))
        XCTAssertEqual(buffer.selections, [NSRange(location: 0, length: 2)])
        engine.feed("V")
        XCTAssertEqual(engine.mode, .visual(.line))
        XCTAssertEqual(buffer.selections, [NSRange(location: 0, length: 4)])
        engine.feed("<Esc>")
        XCTAssertEqual(engine.mode, .normal)
    }

    // MARK: - Insert mode

    func testInsertVariants() {
        XCTAssertEqual(run("a|bc", "ix<Esc>"), "a|xbc")
        XCTAssertEqual(run("a|bc", "ax<Esc>"), "ab|xc")
        XCTAssertEqual(run("  a|bc", "Ix<Esc>"), "  |xabc")
        XCTAssertEqual(run("a|bc", "Ax<Esc>"), "abc|x")
        XCTAssertEqual(run("|a\nb", "ox<Esc>"), "a\n|x\nb")
        XCTAssertEqual(run("a\n|b", "Ox<Esc>"), "a\n|x\nb")
    }

    func testInsertWithACountRepeatsTheText() {
        XCTAssertEqual(run("|b", "3ia<Esc>"), "aa|ab")
    }

    func testInsertModeLeavesTypingToTheEditor() {
        let (engine, _) = make("|abc")
        XCTAssertTrue(engine.handle(.char("i")))
        XCTAssertEqual(engine.mode, .insert)
        XCTAssertFalse(engine.handle(.char("z")), "the editor types it, so auto-pairs and completion keep working")
        XCTAssertFalse(engine.handle(.enter))
        XCTAssertTrue(engine.handle(.escape))
        XCTAssertEqual(engine.mode, .normal)
        // Escape with nothing to cancel is the editor's (find bar, extra carets, popups).
        XCTAssertFalse(engine.handle(.escape))
    }

    func testReplaceMode() {
        XCTAssertEqual(run("|abcd", "Rxy<Esc>"), "x|ycd")
        XCTAssertEqual(run("|ab", "Rxyz<Esc>"), "xy|z")
        // Backspace in replace mode puts the original character back.
        XCTAssertEqual(run("|abcd", "Rxy<BS><Esc>"), "|xbcd")
    }

    // MARK: - Undo, repeat, registers, macros

    func testUndoAndRedo() {
        XCTAssertEqual(run("|abc", "xu"), "|abc")
        XCTAssertEqual(run("|abc", "xu<C-r>"), "|bc")
    }

    func testAnInsertUndoesAsOneStep() {
        XCTAssertEqual(run("|abc", "ixyz<Esc>u"), "|abc")
        XCTAssertEqual(run("foo |bar", "cwbaz<Esc>u"), "foo |bar")
    }

    func testDotRepeatsTheLastChange() {
        XCTAssertEqual(run("|a b c d", "dw.."), "|d")
        XCTAssertEqual(run("|foo bar baz", "cwx<Esc>w."), "x |x baz")
        XCTAssertEqual(run("|a\nb\nc", "A;<Esc>j.j."), "a;\nb;\nc|;")
    }

    func testNamedRegisters() {
        XCTAssertEqual(run("|foo bar", "\"ayww\"aP"), "foo foo| bar")
        // Appending with the capital letter.
        XCTAssertEqual(run("|foo bar", "\"ayiww\"Ayiw\"ap"), "foo bfooba|rar")
    }

    func testYankRegisterSurvivesADelete() {
        XCTAssertEqual(run("|foo bar", "ywwdw\"0p"), "foo foo| ")
    }

    func testBlackHoleRegisterKeepsTheUnnamedOne() {
        XCTAssertEqual(run("|ab cd", "yiww\"_dwP"), "aba|b ")
    }

    func testMacroRecordAndReplay() {
        let (engine, buffer) = make("|1\n2\n3")
        engine.feed("qaA!<Esc>jq")
        XCTAssertNil(engine.recordingRegister)
        XCTAssertEqual(engine.registers.read("a")?.text, "A!<Esc>j")
        engine.feed("2@a")
        XCTAssertEqual(buffer.string, "1!\n2!\n3!")
    }

    func testMarks() {
        XCTAssertEqual(run("a|bc\ndef", "majj`a"), "a|bc\ndef")
        XCTAssertEqual(run("  a|bc\ndef", "maj'a"), "  |abc\ndef")
    }

    // MARK: - Command line

    func testSubstitute() {
        XCTAssertEqual(run("|foo foo\nfoo", ":s/foo/bar/<CR>"), "|bar foo\nfoo")
        XCTAssertEqual(run("|foo foo\nfoo", ":%s/foo/x/g<CR>"), "x x\n|x")
        XCTAssertEqual(run("|a1 b22", ":s/\\d\\+/N/g<CR>"), "|aN bN")
    }

    func testGoToLine() {
        XCTAssertEqual(run("|a\nb\nc", ":3<CR>"), "a\nb\n|c")
    }

    func testDeleteLinesFromTheCommandLine() {
        XCTAssertEqual(run("|a\nb\nc\nd", ":2,3d<CR>"), "a\n|d")
    }

    func testWriteAndQuitGoToTheHost() {
        let (engine, _) = make("|a")
        var actions: [IDEVimHostAction] = []
        engine.performHostAction = { action in
            actions.append(action)
            return true
        }
        engine.feed(":w<CR>:q!<CR>")
        XCTAssertEqual(actions, [.save, .close(force: true)])
    }

    func testStatusShowsPendingKeysAndTheCommandLine() {
        let (engine, _) = make("|abc")
        engine.feed("d2")
        XCTAssertEqual(engine.statusDetail, "d2")
        engine.feed("<Esc>:s/a")
        XCTAssertEqual(engine.statusDetail, ":s/a")
        engine.feed("<Esc>")
        XCTAssertEqual(engine.statusDetail, "")
        XCTAssertEqual(engine.mode.label, "NORMAL")
    }

    // MARK: - Screen columns

    func testBlockSelectionsCountATabAsTheColumnsItCovers() {
        // A tab four columns wide sits over "xxxx" on the next row.
        XCTAssertEqual(run("|\tab\nxxxxyz", "<C-v>jd"), "|ab\nyz")
        let (engine, buffer) = make("|\tx\nabcdef")
        engine.feed("<C-v>jA!<Esc>")
        XCTAssertEqual(buffer.string, "\t!x\nabcd!ef")
    }

    func testUpAndDownKeepTheScreenColumnAcrossTabs() {
        XCTAssertEqual(run("\t|a\nxxxxxb", "j"), "\ta\nxxxx|xb")
        XCTAssertEqual(run("xxxx|xb\n\ta", "j"), "xxxxxb\n\t|a")
    }

    func testBlockInsertSkipsRowsThatEndBeforeTheBlock() {
        let (engine, buffer) = make("|abc\n\nabc")
        engine.feed("<C-v>jjlI-<Esc>")
        XCTAssertEqual(buffer.string, "-abc\n\n-abc")
    }

    func testBlockOtherCornerSwapsTheSides() {
        let (engine, _) = make("|abc\ndef")
        engine.feed("<C-v>jlO")
        XCTAssertEqual(engine.visualHead, 4)
        XCTAssertEqual(engine.visualAnchor, 1)
    }

    func testBlockPutLandsUnderTheCursorPastATab() {
        let (engine, buffer) = make("|ab\ncd\n\tx\nyyyyy")
        engine.feed("<C-v>jy")
        engine.feed("jj$P")
        XCTAssertEqual(buffer.string, "ab\ncd\n\tax\nyyyycy")
    }

    // MARK: - Keys

    func testKeyNotationRoundTrips() {
        let keys = IDEVimKey.parse("d2w<Esc><C-r><lt>")
        XCTAssertEqual(keys, [.char("d"), .char("2"), .char("w"), .escape, .ctrl("r"), .char("<")])
        XCTAssertEqual(IDEVimKey.notation(keys), "d2w<Esc><C-r><lt>")
    }

    func testEventsBecomeVimKeys() throws {
        func event(_ characters: String, keyCode: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
        }
        XCTAssertEqual(IDEVimController.key(for: try event("j", keyCode: 38)), .char("j"))
        XCTAssertEqual(IDEVimController.key(for: try event("J", keyCode: 38, .shift)), .char("J"))
        XCTAssertEqual(IDEVimController.key(for: try event("d", keyCode: 2, .control)), .ctrl("d"))
        XCTAssertEqual(IDEVimController.key(for: try event("\u{1B}", keyCode: 53)), .escape)
        // ⌘ and ⌥ shortcuts and modified arrows stay with the app and the editor.
        XCTAssertNil(IDEVimController.key(for: try event("s", keyCode: 1, .command)))
        XCTAssertNil(IDEVimController.key(for: try event("\u{F702}", keyCode: 123, .shift)))
        XCTAssertNil(IDEVimController.key(for: try event("\u{F704}", keyCode: 122)))
    }
}
