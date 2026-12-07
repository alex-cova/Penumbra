import JavaIntelligence
import XCTest
@testable import Umbra

/// The map between a rendered console page and bytes of the raw Gradle log, which is what lets a
/// selection span viewports, survive new output and name an exact byte range.
final class IDEGradleLogSelectionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// alpha (0..<6), an escaped line with a two-byte character (6..<23), gamma (23..<29).
    private func makeLog() throws -> GradleSessionLog {
        let log = try GradleSessionLog(directory: directory)
        try log.append(Data("alpha\n".utf8), stream: .stdout)
        try log.append(Data("\u{1B}[31mbeta é\u{1B}[0m\n".utf8), stream: .stdout)
        try log.append(Data("gamma\n".utf8), stream: .stderr)
        return log
    }

    private func consoleLog(_ log: GradleSessionLog, notes: Bool = false) throws -> IDEProjectConsoleLog {
        var console = IDEProjectConsoleLog()
        console.reset()
        if notes { console.appendNote("started") }
        for line in try log.displaySourceLines(in: 0..<log.snapshot.bytes) {
            console.appendProcessLine(IDEProjectOutputLine(
                stream: line.stream == .stdout ? .stdout : .stderr, text: line.text, source: line.source
            ))
        }
        if notes { console.appendNote("finished") }
        return console
    }

    private func map(_ console: IDEProjectConsoleLog, notice: Int = 0, bytes: Range<UInt64> = 0..<29) -> IDEGradleLogPageMap {
        IDEGradleLogPageMap(lines: console.lines, noticeLength: notice, bytes: bytes)
    }

    func testASelectionInsideALineIsTheBytesOfItsCharacters() throws {
        let page = map(try consoleLog(makeLog()))
        // "beta" starts at the line, so it includes the leading escape; it ends after the "a".
        XCTAssertEqual(page.rawRange(for: NSRange(location: 6, length: 4)), 6..<15)
        // Exactly the two bytes of "é".
        XCTAssertEqual(page.rawRange(for: NSRange(location: 11, length: 1)), 16..<18)
        // The whole line with its newline reaches the next line's first byte.
        XCTAssertEqual(page.rawRange(for: NSRange(location: 6, length: 7)), 6..<23)
    }

    func testTheRangeMapsBackToTheSameCharacters() throws {
        let page = map(try consoleLog(makeLog()))
        for range in [NSRange(location: 6, length: 4), NSRange(location: 11, length: 1),
                      NSRange(location: 6, length: 7), NSRange(location: 2, length: 15), NSRange(location: 0, length: 19)] {
            let raw = try XCTUnwrap(page.rawRange(for: range))
            XCTAssertEqual(page.nsRange(for: raw), range, "\(range)")
        }
    }

    func testAByteInsideACharacterSelectsTheWholeCharacter() throws {
        let page = map(try consoleLog(makeLog()))
        XCTAssertEqual(page.nsRange(for: 17..<18), NSRange(location: 11, length: 1))
    }

    func testTheDecodedTextOfTheRangeIsTheSelectedText() throws {
        let log = try makeLog()
        let page = map(try consoleLog(log))
        let raw = try XCTUnwrap(page.rawRange(for: NSRange(location: 6, length: 7)))
        var text = ""
        _ = try log.displayText(in: raw, limit: 1 << 20) { text += $0 }
        XCTAssertEqual(text, "beta é\n")
        let exported = directory.appendingPathComponent("selection")
        try log.export(range: raw, to: exported)
        XCTAssertEqual(try Data(contentsOf: exported), Data("\u{1B}[31mbeta é\u{1B}[0m\n".utf8))
    }

    func testASelectionThatContinuesPastThePageIsClampedToIt() throws {
        let page = map(try consoleLog(makeLog()))
        XCTAssertEqual(page.nsRange(for: 0..<10), NSRange(location: 0, length: 6))
        XCTAssertEqual(page.nsRange(for: 11..<10_000), NSRange(location: 6, length: 13))
        XCTAssertNil(page.nsRange(for: 100..<200))
    }

    func testTheNoticeAndNotesShiftTextButHaveNoBytes() throws {
        let console = try consoleLog(makeLog(), notes: true)
        let page = map(console, notice: 30)
        // "started\n" is 8 units after the 30 of the notice.
        XCTAssertEqual(page.sourcedUTF16Range, 38..<(38 + 6 + 7 + 6))
        XCTAssertEqual(page.boundary(atUTF16: 5, isEnd: false), 0)
        XCTAssertEqual(page.boundary(atUTF16: 32, isEnd: false), 0)
        XCTAssertEqual(page.rawRange(for: NSRange(location: 44, length: 7)), 6..<23)
        XCTAssertEqual(page.nsRange(for: 6..<23), NSRange(location: 44, length: 7))
    }

    func testNewOutputDoesNotMoveASelection() throws {
        let log = try makeLog()
        let before = map(try consoleLog(log))
        let selected = 6..<23 as Range<UInt64>
        let range = try XCTUnwrap(before.nsRange(for: selected))
        try log.append(Data("delta\n".utf8), stream: .stdout)
        let after = map(try consoleLog(log), bytes: 0..<35)
        XCTAssertEqual(after.nsRange(for: selected), range)
    }

    func testInterleavedStreamsSelectTheBytesBetweenTheEnds() throws {
        let log = try GradleSessionLog(directory: directory)
        try log.append(Data("ab".utf8), stream: .stdout)
        try log.append(Data("XY\n".utf8), stream: .stderr)
        try log.append(Data("cd\n".utf8), stream: .stdout)
        let page = map(try consoleLog(log), bytes: 0..<8)
        // Display order is "XY", "abcd". Selecting "Y", the break and "abc" is the byte range between
        // its two ends ("Y" to "c"), which is not display order: "ab" came before "XY" in the log.
        let selected = NSRange(location: 1, length: 5)
        let raw = try XCTUnwrap(page.rawRange(for: selected))
        XCTAssertEqual(raw, 3..<6)
        // The same bytes highlight the same characters, and Copy decodes exactly those bytes.
        XCTAssertEqual(page.nsRange(for: raw), selected)
        var text = ""
        _ = try log.displayText(in: raw, limit: 1 << 20) { text += $0 }
        XCTAssertEqual(text, "Y\nc")
    }

    func testTheSelectionModelKeepsItsAnchor() {
        var selection = IDEGradleLogSelection(anchor: 100, head: 200)
        XCTAssertEqual(selection.range, 100..<200)
        selection = selection.extended(to: 40)
        XCTAssertEqual(selection.range, 40..<100)
        XCTAssertEqual(selection.anchor, 100)
        XCTAssertEqual(selection.byteCount, 60)
        XCTAssertNil(IDEGradleLogSelection.all(of: 0))
        XCTAssertEqual(IDEGradleLogSelection.all(of: 9)?.range, 0..<9)
    }
}
