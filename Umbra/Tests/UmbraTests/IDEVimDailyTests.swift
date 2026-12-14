import XCTest

@testable import Umbra

/// The parts of Vim mode a daily user reaches for beyond the core: substitutions over many
/// lines, chords and `<expr>` in mappings, surround, `gn`, `gf`, `:g`, `:m`, `:t`, `:reg` and the
/// argument and indent objects. Text is written with `|` where the cursor is.
@MainActor
final class IDEVimDailyTests: XCTestCase {
    private func make(_ marked: String) -> (IDEVimEngine, IDEVimStringBuffer) {
        let cursor = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "")
        let buffer = IDEVimStringBuffer(text, cursor: cursor == NSNotFound ? 0 : cursor)
        let engine = IDEVimEngine(buffer: buffer, registers: IDEVimRegisters())
        return (engine, buffer)
    }

    private func render(_ buffer: IDEVimStringBuffer) -> String {
        let text = buffer.string as NSString
        let cursor = min(buffer.selections.first?.location ?? 0, text.length)
        return text.replacingCharacters(in: NSRange(location: cursor, length: 0), with: "|")
    }

    @discardableResult
    private func run(_ marked: String, _ keys: String) -> String {
        let (engine, buffer) = make(marked)
        engine.feed(keys)
        return render(buffer)
    }

    /// The text after `keys`, without the cursor.
    private func text(_ marked: String, _ keys: String) -> String {
        let (engine, buffer) = make(marked)
        engine.feed(keys)
        return buffer.string
    }

    // MARK: - :s

    func testSubstituteAcrossLines() {
        XCTAssertEqual(text("|a\nb\nc", ":%s/a\\nb/X/<CR>"), "X\nc")
        // A negated class stays on its line.
        XCTAssertEqual(text("|ab\ncd", ":%s/a[^x]*/Z/<CR>"), "Z\ncd")
    }

    func testSubstitutePatternAtoms() {
        XCTAssertEqual(text("foo bar\nfoo baz", ":%s/foo \\zsba/XY/g<CR>"), "foo XYr\nfoo XYz")
        XCTAssertEqual(text("|ab12cd345", ":s/\\v\\d{2,3}/#/g<CR>"), "ab#cd#")
        XCTAssertEqual(text("|ab12cd345", ":s/\\d\\{3}/#/<CR>"), "ab12cd#")
    }

    func testSubstituteReplacementCase() {
        XCTAssertEqual(text("|hello world", ":s/\\w\\+/\\u&/g<CR>"), "Hello World")
        XCTAssertEqual(text("|hello world", ":s/o/\\U&x/<CR>"), "hellOX world")
        // `~` is the previous replacement.
        XCTAssertEqual(text("|ac", ":s/a/b/<CR>:s/c/~d/<CR>"), "bbd")
    }

    func testSubstituteOnTheVisualRange() {
        XCTAssertEqual(text("|a\na\na", "Vj:s/a/b/<CR>"), "b\nb\na")
    }

    // MARK: - Keys and mappings

    func testChordNotation() {
        XCTAssertEqual(IDEVimKey.parse("<D-s>").map(\.description), ["<D-s>"])
        XCTAssertEqual(IDEVimKey.parse("<M-j>").map(\.description), ["<M-j>"])
        XCTAssertEqual(IDEVimKey.parse("<F5>").map(\.description), ["<F5>"])
        XCTAssertTrue(IDEVimKey.parse("<D-s>")[0].isMappingOnly)
        XCTAssertTrue(IDEVimKey.parse("<F5>")[0].isMappingOnly)
        XCTAssertFalse(IDEVimKey.parse("x")[0].isMappingOnly)
        // A lone character in brackets is three keys, as in Vim.
        XCTAssertEqual(IDEVimKey.parse("<a>").count, 3)
    }

    func testChordsReachVimOnlyWhenMapped() {
        let (engine, buffer) = make("|a\nb")
        engine.feed(":nnoremap <lt>D-s> dd<CR>")
        XCTAssertTrue(engine.mapsChord(IDEVimKey.parse("<D-s>")[0]))
        XCTAssertFalse(engine.mapsChord(IDEVimKey.parse("<D-x>")[0]))
        XCTAssertFalse(engine.handle(IDEVimKey.parse("<D-x>")[0]))
        engine.feed("<D-s>")
        XCTAssertEqual(render(buffer), "|b")
    }

    func testExpressionMappings() {
        XCTAssertEqual(run("|ab", ":nnoremap <lt>expr> Q 'xd'[0]<CR>Q"), "|b")
        XCTAssertEqual(run("|a\nb", ":nnoremap <lt>expr> Q 'd' . 'd'<CR>Q"), "|b")
        XCTAssertEqual(run("a\n|b", ":nnoremap <lt>expr> Q line('.') == 2 ? 'dd' : 'x'<CR>Q"), "|a")
        XCTAssertEqual(run("|a", ":nnoremap <lt>expr> Q mode() ==# 'n' ? 'x' : ''<CR>Q"), "|")
        XCTAssertEqual(
            run("|a", ":inoremap <lt>expr> <lt>Tab> pumvisible() ? '<lt>C-n>' : '!'<CR>i<Tab><Esc>"),
            "|!a"
        )
    }

    // MARK: - Surround

    func testAddSurround() {
        XCTAssertEqual(run("|foo bar", "ysiw)"), "|(foo) bar")
        XCTAssertEqual(run("|foo bar", "ysiw("), "|( foo ) bar")
        XCTAssertEqual(run("|foo bar", "ysw\""), "|\"foo\" bar")
        XCTAssertEqual(run("  |foo bar", "yss]"), "  |[foo bar]")
        XCTAssertEqual(run("|foo bar", "veS\""), "|\"foo\" bar")
        XCTAssertEqual(run("|a\nb", "ysiw)j."), "(a)\n|(b)")
    }

    func testDeleteAndChangeSurround() {
        XCTAssertEqual(run("say \"h|i\"", "ds\""), "say |hi")
        XCTAssertEqual(run("f(| a )", "ds("), "f|a")
        XCTAssertEqual(run("f(|a)", "ds)"), "f|a")
        XCTAssertEqual(run("\"h|i\"", "cs\"'"), "|'hi'")
        XCTAssertEqual(run("(|a)", "cs)]"), "|[a]")
        XCTAssertEqual(run("(|a)", "cs)["), "|[ a ]")
    }

    // MARK: - gn

    func testChangeAndDeleteTheNextMatch() {
        XCTAssertEqual(text("|foo x foo", "/foo<CR>cgnbar<Esc>"), "foo x bar")
        XCTAssertEqual(text("|a foo foo", "/foo<CR>cgnX<Esc>."), "a X X")
        XCTAssertEqual(text("|ab ab", "/ab<CR>dgn"), "ab ")
        XCTAssertEqual(text("|x foo y", "/foo<CR>0gnd"), "x  y")
    }

    // MARK: - :g, :m, :t, :reg

    func testGlobal() {
        XCTAssertEqual(text("|a1\nb\na2\nc", ":g/a/d<CR>"), "b\nc")
        XCTAssertEqual(text("|a1\nb\na2\nc", ":v/a/d<CR>"), "a1\na2")
        XCTAssertEqual(text("|a1\nb\na2\nc", ":g!/a/d<CR>"), "a1\na2")
        XCTAssertEqual(text("|1\n2\n3", ":g/^/m0<CR>"), "3\n2\n1")
        XCTAssertEqual(text("|a\nb\na", ":g/a/s/a/x/<CR>"), "x\nb\nx")
        XCTAssertEqual(text("|a\nb\na", ":g/a/normal Ay<CR>"), "ay\nb\nay")
        // One undo takes the whole command back.
        XCTAssertEqual(text("|a1\nb\na2\nc", ":g/a/d<CR>u"), "a1\nb\na2\nc")
    }

    func testMoveAndCopyLines() {
        XCTAssertEqual(run("|a\nb\nc", ":m+1<CR>"), "b\n|a\nc")
        XCTAssertEqual(run("|a\nb\nc", ":m$<CR>"), "b\nc\n|a")
        XCTAssertEqual(run("a\nb\n|c", ":m0<CR>"), "|c\na\nb")
        XCTAssertEqual(run("a\nb\n|c", ":m-2<CR>"), "a\n|c\nb")
        XCTAssertEqual(text("|a\nb\nc\nd", ":1,2m$<CR>"), "c\nd\na\nb")
        XCTAssertEqual(run("|a\nb", ":t.<CR>"), "a\n|a\nb")
        XCTAssertEqual(text("|a\nb", ":t$<CR>"), "a\nb\na")
        XCTAssertEqual(text("a\n|b", ":co0<CR>"), "b\na\nb")
    }

    func testRegistersListing() {
        let (engine, _) = make("|abc")
        engine.feed("\"ayiw:reg a<CR>")
        XCTAssertEqual(engine.message, "\"a abc")
    }

    // MARK: - Text objects

    func testArgumentObject() {
        XCTAssertEqual(text("f(a, |bc, d)", "dia"), "f(a, , d)")
        XCTAssertEqual(text("f(a, |bc, d)", "daa"), "f(a, d)")
        XCTAssertEqual(text("f(a, |d)", "daa"), "f(a)")
        XCTAssertEqual(text("f(|a, b)", "daa"), "f(b)")
        XCTAssertEqual(text("f(g(|1, 2), 3)", "dia"), "f(g(, 2), 3)")
    }

    func testIndentObject() {
        XCTAssertEqual(text("a:\n  |b\n  c\nd", "dii"), "a:\nd")
        XCTAssertEqual(text("a:\n  |b\n  c\nd", "dai"), "d")
        XCTAssertEqual(text("def:\n  |x\n\n  y\nz", "dii"), "def:\nz")
    }

    // MARK: - gf

    func testGoToFileOpensTheNameUnderTheCursor() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vim-gf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "x".write(to: folder.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)

        let (engine, buffer) = make("see |b.swift:3 here")
        buffer.documentPath = folder.appendingPathComponent("a.swift").path
        var opened: [IDEVimHostAction] = []
        engine.performHostAction = { action in
            opened.append(action)
            return true
        }
        engine.feed("gf")
        guard case .openFile(let path, let row, _, let split)? = opened.first else {
            return XCTFail("gf opened nothing: \(String(describing: engine.message))")
        }
        XCTAssertEqual((path as NSString).lastPathComponent, "b.swift")
        XCTAssertEqual(row, 2)
        XCTAssertNil(split)

        engine.feed("$gf")
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(engine.message, "Can't find file \"here\"")
    }
}
