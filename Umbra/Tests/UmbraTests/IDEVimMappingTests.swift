import XCTest

@testable import Umbra

/// Vim mode's mappings, marks that follow edits, file marks, and the ex commands for files,
/// splits and tabs, against an in-memory buffer and a host that records what it was asked.
@MainActor
final class IDEVimMappingTests: XCTestCase {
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

    /// The host actions `keys` asked for.
    private func actions(_ keys: String, path: String? = "/p/src/a.swift") -> [IDEVimHostAction] {
        let (engine, buffer) = make("|abc\ndef")
        buffer.documentPath = path
        var actions: [IDEVimHostAction] = []
        engine.performHostAction = { action in
            actions.append(action)
            return true
        }
        engine.hostQuery = { query in query == .projectRoot ? "/p" : nil }
        engine.feed(keys)
        return actions
    }

    // MARK: - Mappings

    func testNoremapRunsTheRightSideAsIs() {
        XCTAssertEqual(run("|a\nb", ":nnoremap x dd<CR>x"), "|b")
    }

    func testMapMapsItsRightSideAgainButNoremapDoesNot() {
        XCTAssertEqual(run("|ab\ncd", ":nnoremap x dd<CR>:nmap Q x<CR>Q"), "|cd")
        XCTAssertEqual(run("|ab\ncd", ":nnoremap x dd<CR>:nnoremap Q x<CR>Q"), "|b\ncd")
    }

    func testARightSideStartingWithItsLeftSideDoesNotMapItAgain() {
        XCTAssertEqual(run("|ab", ":nmap x xp<CR>x"), "b|a")
    }

    func testRecursiveMappingStops() {
        let (engine, _) = make("|ab")
        engine.feed(":nmap a b<CR>:nmap b a<CR>a")
        XCTAssertEqual(engine.message, "Recursive mapping")
    }

    func testLeader() {
        XCTAssertEqual(run("|a\nb", ":nnoremap <Leader>d dd<CR>\\d"), "|b")
        XCTAssertEqual(run("|a\nb", ":let mapleader = \",\"<CR>:nnoremap <leader>d dd<CR>,d"), "|b")
    }

    func testUnmap() {
        XCTAssertEqual(run("|ab", ":nnoremap x dd<CR>:nunmap x<CR>x"), "|b")
    }

    func testInsertMappingWaitsForItsSecondKey() {
        let (engine, buffer) = make("|")
        engine.feed(":inoremap jk <lt>Esc><CR>")
        engine.feed("ajk")
        XCTAssertEqual(engine.mode, .normal)
        XCTAssertEqual(buffer.string, "")
        // A key that ends the match types what was held.
        engine.feed("ajx")
        XCTAssertEqual(buffer.string, "jx")
    }

    func testHeldKeyIsTypedWhenTheTimeoutRunsOut() {
        let (engine, buffer) = make("|")
        var requests: [Int] = []
        engine.onMapTimeoutRequest = { _, generation in requests.append(generation) }
        engine.feed(":inoremap jk <lt>Esc><CR>ij")
        XCTAssertEqual(buffer.string, "")
        XCTAssertEqual(engine.statusDetail, "j")
        XCTAssertEqual(requests.count, 1)
        engine.mapTimeoutElapsed(generation: requests[0])
        XCTAssertEqual(buffer.string, "j")
        XCTAssertEqual(engine.mode, .insert)
        // A late timeout for keys already run does nothing.
        engine.mapTimeoutElapsed(generation: requests[0])
        XCTAssertEqual(buffer.string, "j")
    }

    func testOperatorPendingMapping() {
        XCTAssertEqual(run("foo b|ar baz", ":onoremap w iw<CR>dw"), "foo | baz")
        // Normal-mode mappings don't apply after an operator.
        XCTAssertEqual(run("|ab cd", ":nnoremap w x<CR>dw"), "|cd")
    }

    func testKeysAfterACommandAreNotMapped() {
        // `fx` finds an x; the mapping of x doesn't apply to it.
        XCTAssertEqual(run("|abxc", ":nnoremap x dd<CR>fx"), "ab|xc")
    }

    func testNormalBangIgnoresMappings() {
        XCTAssertEqual(run("|ab\ncd", ":nnoremap x dd<CR>:normal! x<CR>"), "|b\ncd")
        XCTAssertEqual(run("|ab\ncd", ":nnoremap x dd<CR>:normal x<CR>"), "|cd")
    }

    func testMacrosKeepTheKeysAsTyped() {
        let (engine, _) = make("|a\nb\nc")
        engine.feed(":nnoremap x dd<CR>qaxq")
        XCTAssertEqual(engine.registers.read("a")?.text, "x")
    }

    func testListingMappings() {
        let (engine, _) = make("|a")
        engine.feed(":nnoremap x dd<CR>:nmap<CR>")
        XCTAssertTrue(engine.statusDetail.contains("dd"), engine.statusDetail)
    }

    func testMapCommandNames() {
        XCTAssertEqual(IDEVimConfiguration.mapCommand(name: "nn", bang: false)?.modes, [.normal])
        XCTAssertEqual(IDEVimConfiguration.mapCommand(name: "nn", bang: false)?.kind, .map(noremap: true))
        XCTAssertEqual(IDEVimConfiguration.mapCommand(name: "ino", bang: false)?.modes, [.insert])
        XCTAssertEqual(IDEVimConfiguration.mapCommand(name: "xmap", bang: false)?.modes, [.visual])
        XCTAssertEqual(IDEVimConfiguration.mapCommand(name: "map", bang: true)?.modes, [.insert, .commandLine])
        XCTAssertEqual(IDEVimConfiguration.mapCommand(name: "nunmap", bang: false)?.kind, .unmap)
        XCTAssertNil(IDEVimConfiguration.mapCommand(name: "ma", bang: false))
        XCTAssertNil(IDEVimConfiguration.mapCommand(name: "m", bang: false))
    }

    func testVimrcSkipsCommentsAndUnknownCommands() {
        let configuration = IDEVimConfiguration()
        let problems = configuration.source("""
        " my vimrc
        let mapleader = ","
        set ignorecase smartcase relativenumber
        syntax on
        nnoremap <leader>w :w<CR>
        nnoremap <Plug>thing :w<CR>
        """)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertNotNil(configuration.lookup(IDEVimKey.parse(",w"), in: .normal).exact)
        XCTAssertTrue(configuration.ignoreCase)
        XCTAssertTrue(configuration.smartCase)
    }

    func testSmartCase() {
        XCTAssertEqual(run("|x foo FOO", ":set ic<CR>/FOO<CR>"), "x |foo FOO")
        XCTAssertEqual(run("|x foo FOO", ":set ic scs<CR>/FOO<CR>"), "x foo |FOO")
        XCTAssertEqual(run("|x Foo foo", ":set ic scs<CR>/foo<CR>"), "x |Foo foo")
    }

    // MARK: - Marks that follow edits

    func testMarksMoveWithLinesAddedAbove() {
        XCTAssertEqual(run("a\n|b", "maggOx<Esc>G'a"), "x\na\n|b")
    }

    func testMarksMoveWithLinesDeletedAbove() {
        XCTAssertEqual(run("a\nb\n|c", "maggdd'a"), "b\n|c")
    }

    func testMarksFollowAnEditFromOutsideVim() {
        let (engine, buffer) = make("a\n|b")
        engine.feed("ma")
        buffer.replace(NSRange(location: 0, length: 0), with: "x\n")
        engine.feed("gg'a")
        XCTAssertEqual(render(buffer), "x\na\n|b")
    }

    func testMarksStayWithTheirDocument() {
        let (engine, buffer) = make("a\n|b")
        buffer.documentKey = "one"
        engine.feed("ma")
        buffer.documentKey = "two"
        engine.feed("gg'a")
        XCTAssertEqual(render(buffer), "|a\nb")
        buffer.documentKey = "one"
        engine.feed("'a")
        XCTAssertEqual(render(buffer), "a\n|b")
    }

    func testFileMarkInAnotherFileOpensIt() {
        let (engine, buffer) = make("a\n|b")
        buffer.documentPath = "/p/a.swift"
        var actions: [IDEVimHostAction] = []
        engine.performHostAction = { action in
            actions.append(action)
            return true
        }
        engine.feed("mA")
        buffer.documentPath = "/p/b.swift"
        engine.feed("'A`A")
        XCTAssertEqual(actions, [
            .openFile(path: "/p/a.swift", row: 1, column: nil, split: nil),
            .openFile(path: "/p/a.swift", row: 1, column: 0, split: nil),
        ])
        buffer.documentPath = "/p/a.swift"
        engine.feed("gg'A")
        XCTAssertEqual(render(buffer), "a\n|b")
    }

    func testDotRepeatsTheInsertAfterAnEditElsewhere() {
        let (engine, buffer) = make("|a\nb")
        engine.feed("A!")
        // A formatter or an import added at the top while typing.
        buffer.replace(NSRange(location: 0, length: 0), with: "x")
        buffer.selections = [NSRange(location: 3, length: 0)]
        engine.feed("<Esc>j.")
        XCTAssertEqual(render(buffer), "xa!\nb|!")
    }

    // MARK: - Files, splits and tabs

    func testEditOpensAFileFromTheProjectFolder() {
        XCTAssertEqual(actions(":e src/b.swift<CR>"), [.openFile(path: "/p/src/b.swift", row: nil, column: nil, split: nil)])
        XCTAssertEqual(actions(":e<CR>:e!<CR>"), [.reloadFile(force: false), .reloadFile(force: true)])
        XCTAssertEqual(actions(":sp %:h/c.swift<CR>"), [.openFile(path: "/p/src/c.swift", row: nil, column: nil, split: .below)])
        XCTAssertEqual(actions(":vs<CR>:new<CR>:only<CR>:close<CR>"), [.split(.right), .newFile(split: .below), .onlyPane, .closePane])
    }

    func testTabCommands() {
        XCTAssertEqual(actions(":bn<CR>:bp<CR>:3b<CR>:b foo<CR>"), [
            .selectTab(.next), .selectTab(.previous), .selectTab(.number(3)), .selectTab(.named("foo")),
        ])
        XCTAssertEqual(actions("gtgT3gt"), [.selectTab(.next), .selectTab(.previous), .selectTab(.number(3))])
    }

    func testWindowCommands() {
        XCTAssertEqual(actions("<C-w>l<C-w>j<C-w>w<C-w>v<C-w>s<C-w>o<C-w>c"), [
            .focusPane(.right), .focusPane(.down), .focusPane(.next),
            .split(.right), .split(.below), .onlyPane, .closePane,
        ])
    }

    func testSourceGoesToTheHost() {
        XCTAssertEqual(actions(":so ~/.umbravimrc<CR>", path: nil).count, 1)
    }

    func testExpandPath() {
        let home = "/home/u"
        XCTAssertEqual(IDEVimEngine.expandPath("%:h/x.swift", currentFile: "/p/src/a.swift", projectRoot: "/p", home: home), "/p/src/x.swift")
        XCTAssertEqual(IDEVimEngine.expandPath("%:t:r", currentFile: "/p/src/a.swift", projectRoot: "/p", home: home), "/p/a")
        XCTAssertEqual(IDEVimEngine.expandPath("~/notes.md", currentFile: nil, projectRoot: nil, home: home), "/home/u/notes.md")
        XCTAssertEqual(IDEVimEngine.expandPath("b.swift", currentFile: "/q/a.swift", projectRoot: nil, home: home), "/q/b.swift")
        XCTAssertEqual(IDEVimEngine.expandPath("my\\ file", currentFile: nil, projectRoot: "/p", home: home), "/p/my file")
        XCTAssertNil(IDEVimEngine.expandPath("%", currentFile: nil, projectRoot: "/p", home: home))
    }

    func testPaneNeighbour() {
        // Two panes side by side, a third under the right one (y grows up).
        let left = CGRect(x: 0, y: 0, width: 100, height: 200)
        let topRight = CGRect(x: 100, y: 100, width: 100, height: 100)
        let bottomRight = CGRect(x: 100, y: 0, width: 100, height: 100)
        let ids = (UUID(), UUID(), UUID())
        let frames = [(ids.0, left), (ids.1, topRight), (ids.2, bottomRight)].map { (id: $0.0, frame: $0.1) }
        XCTAssertEqual(IDEVimController.neighbour(of: topRight, among: frames.filter { $0.id != ids.1 }, toward: .down), ids.2)
        XCTAssertEqual(IDEVimController.neighbour(of: topRight, among: frames.filter { $0.id != ids.1 }, toward: .left), ids.0)
        XCTAssertNil(IDEVimController.neighbour(of: topRight, among: frames.filter { $0.id != ids.1 }, toward: .up))
    }
}
