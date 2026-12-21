import EditorIntelligence
import Foundation
import XCTest
@testable import Umbra

/// The multibuffer's model: excerpts from hits, the one text they are laid out as, the edits that
/// text accepts, and writing an edited excerpt back.
@MainActor
final class IDEMultiBufferModelTests: XCTestCase {
    private let fileA = URL(fileURLWithPath: "/project/A.swift").standardizedFileURL
    private let fileB = URL(fileURLWithPath: "/project/B.swift").standardizedFileURL
    private let marker = String(IDEMultiBufferLayout.marker)

    private func numbered(_ count: Int, name: String = "line") -> String {
        (1...count).map { "\(name) \($0)\n" }.joined()
    }

    private func hit(_ url: URL, line: Int, column: Int = 0, length: Int = 4, kind: IDEMultiBufferHit.Kind = .match) -> IDEMultiBufferHit {
        IDEMultiBufferHit(url: url, startLine: line, startColumn: column, endLine: line, endColumn: column + length, kind: kind)
    }

    // MARK: - Lines

    func testLinesKeepTheirBreaks() {
        let units = Array("a\r\nb\rc\nd".utf16)
        let lines = IDEMultiBufferLines.ranges(units)
        XCTAssertEqual(lines.map { IDEMultiBufferLines.string(units, $0) }, ["a\r\n", "b\r", "c\n", "d"])
        XCTAssertEqual(lines.map { IDEMultiBufferLines.contentLength(of: $0, in: units) }, [1, 1, 1, 1])
        XCTAssertTrue(IDEMultiBufferLines.ranges("").isEmpty)
        XCTAssertEqual(IDEMultiBufferLines.ranges("x\n").count, 1)
    }

    // MARK: - Navigation targets

    private func location(_ url: URL?, line: Int, target: Location.Target = .source) -> Location {
        let start = TextPosition(line: line, column: 2, utf16Offset: 0)
        let end = TextPosition(line: line, column: 6, utf16Offset: 4)
        return Location(
            documentID: DocumentID(),
            url: url,
            range: EditorIntelligence.TextRange(start: start, end: end),
            displayName: "target",
            target: target
        )
    }

    func testNavigationTargetsBecomeHitsAndTheRestAreCounted() {
        let library = URL(fileURLWithPath: "/cache/attached-sources/Lib.java")
        let locations = [
            location(fileA, line: 3),
            location(library, line: 1),
            location(nil, line: 0, target: .package("java.util")),
            location(fileB, line: 7),
            location(fileA.deletingLastPathComponent(), line: 0, target: .directory)
        ]
        let result = IDEMultiBufferHit.hits(from: locations) { $0 != library }
        XCTAssertEqual(result.skipped, 3)
        XCTAssertEqual(result.hits.map(\.url), [fileA, fileB])
        XCTAssertEqual(result.hits.map(\.startLine), [3, 7])
        XCTAssertEqual(result.hits.first?.startColumn, 2)
        XCTAssertEqual(result.hits.first?.endColumn, 6)
        XCTAssertTrue(result.hits.allSatisfy { $0.kind == .match })
    }

    func testAMultibufferIsOfferedForTwoOrMoreFiles() {
        XCTAssertFalse(IDEWorkspace.canOpenInMultiBuffer([location(fileA, line: 1)]))
        XCTAssertFalse(IDEWorkspace.canOpenInMultiBuffer([location(fileA, line: 1), location(nil, line: 0, target: .package("p"))]))
        XCTAssertTrue(IDEWorkspace.canOpenInMultiBuffer([location(fileA, line: 1), location(fileB, line: 2)]))
    }

    // MARK: - Building

    func testHitsBecomeExcerptsWithContextAndCloseOnesMerge() {
        let source = numbered(30)
        let excerpts = IDEMultiBufferBuilder.excerpts(
            for: [hit(fileA, line: 10), hit(fileA, line: 13), hit(fileA, line: 25)],
            context: 2
        ) { _ in source }
        XCTAssertEqual(excerpts.count, 2)
        // Lines 8...15 (0-based): 10 and 13 with two lines around each, merged.
        XCTAssertEqual(excerpts[0].startLine, 8)
        XCTAssertEqual(excerpts[0].text, (9...16).map { "line \($0)\n" }.joined())
        XCTAssertEqual(excerpts[0].marks.count, 2)
        XCTAssertEqual(excerpts[1].startLine, 23)
        XCTAssertEqual(excerpts[1].originalLineCount, 5)
    }

    func testExcerptsKeepTheOrderOfTheirFilesFirstHits() {
        let excerpts = IDEMultiBufferBuilder.excerpts(
            for: [hit(fileB, line: 0), hit(fileA, line: 0), hit(fileB, line: 20)],
            context: 1
        ) { _ in self.numbered(25) }
        XCTAssertEqual(excerpts.map(\.url), [fileB, fileB, fileA])
        XCTAssertEqual(excerpts.map(\.startLine), [0, 19, 0])
    }

    func testMarkSitsOnTheHitInsideTheExcerpt() {
        let source = "zero\none two\nthree\n"
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 1, column: 4, length: 3)], context: 1) { _ in source }
        let excerpt = excerpts[0]
        let marked = (excerpt.text as NSString).substring(with: excerpt.marks[0].range)
        XCTAssertEqual(marked, "two")
    }

    func testAnEmptyHitAtTheEndOfALineMarksTheCharacterBeforeIt() {
        let source = "let x = 1\n"
        let excerpts = IDEMultiBufferBuilder.excerpts(
            for: [IDEMultiBufferHit(url: fileA, startLine: 0, startColumn: 9, endLine: 0, endColumn: 9, kind: .error)],
            context: 0
        ) { _ in source }
        XCTAssertEqual(excerpts[0].marks[0].range, NSRange(location: 8, length: 1))
    }

    func testUnreadableFilesAreLeftOut() {
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 0), hit(fileB, line: 0)]) { url in
            url == self.fileA ? nil : "only\n"
        }
        XCTAssertEqual(excerpts.map(\.url), [fileB])
    }

    // MARK: - Layout

    private func twoExcerpts() -> [IDEMultiBufferExcerpt] {
        [
            IDEMultiBufferExcerpt(id: 0, url: fileA, startLine: 4, originalText: "a\nb\n", text: "a\nb\n", marks: [], marksText: "a\nb\n"),
            IDEMultiBufferExcerpt(id: 1, url: fileB, startLine: 0, originalText: "x\ny", text: "x\ny", marks: [], marksText: "x\ny"),
        ]
    }

    func testLayoutPutsAHeaderAboveEachExcerptAndNumbersRowsByFileLine() {
        let layout = IDEMultiBufferLayout(excerpts: twoExcerpts(), titles: ["A.swift:5", "B.swift:1"], headerPrefix: "// ")
        XCTAssertEqual(layout.text, "// \(marker) A.swift:5\na\nb\n// \(marker) B.swift:1\nx\ny\n")
        XCTAssertEqual(layout.headerRows, [0, 3])
        XCTAssertEqual(layout.sourceLines, [nil, 5, 6, nil, 1, 2])
        XCTAssertEqual(layout.rowExcerpts, [0, 0, 0, 1, 1, 1])
    }

    func testMarksMoveIntoTheLaidOutText() {
        var excerpts = twoExcerpts()
        excerpts[1].marks = [IDEMultiBufferMark(range: NSRange(location: 2, length: 1), kind: .match)]
        let layout = IDEMultiBufferLayout(excerpts: excerpts, titles: ["A", "B"], headerPrefix: "")
        XCTAssertEqual((layout.text as NSString).substring(with: layout.marks[0].range), "y")
        // Edited, the excerpt's marks would point at the wrong characters: they go.
        excerpts[1].text = "x\nyy"
        XCTAssertTrue(IDEMultiBufferLayout(excerpts: excerpts, titles: ["A", "B"], headerPrefix: "").marks.isEmpty)
    }

    func testBodiesReadTheEditsBackInTheShapeOfTheFile() {
        let excerpts = twoExcerpts()
        let originals = excerpts.map(\.originalText)
        let layout = IDEMultiBufferLayout(excerpts: excerpts, titles: ["A", "B"], headerPrefix: "// ")
        XCTAssertEqual(IDEMultiBufferLayout.bodies(in: layout.text, headerPrefix: "// ", originalTexts: originals), originals)

        // A line typed at the very end belongs to the last excerpt, which ends the file without a break.
        let typedAtEnd = layout.text + "z"
        XCTAssertEqual(IDEMultiBufferLayout.bodies(in: typedAtEnd, headerPrefix: "// ", originalTexts: originals), ["a\nb\n", "x\ny\nz"])

        // An excerpt emptied out.
        let emptied = layout.text.replacingOccurrences(of: "\nx\ny\n", with: "\n")
        XCTAssertEqual(IDEMultiBufferLayout.bodies(in: emptied, headerPrefix: "// ", originalTexts: originals), ["a\nb\n", ""])
    }

    func testBodiesRefuseATextWhoseHeadersDoNotMatch() {
        let originals = twoExcerpts().map(\.originalText)
        XCTAssertNil(IDEMultiBufferLayout.bodies(in: "// \(marker) A\na\n", headerPrefix: "// ", originalTexts: originals))
        XCTAssertNil(IDEMultiBufferLayout.bodies(in: "stray\n// \(marker) A\na\n// \(marker) B\nx\n", headerPrefix: "// ", originalTexts: originals))
    }

    func testNormalizingMatchesTheOriginalsLastBreak() {
        XCTAssertEqual(IDEMultiBufferLayout.normalized("a\nb", like: "a\n"), "a\nb\n")
        XCTAssertEqual(IDEMultiBufferLayout.normalized("a\nb", like: "a\r\n"), "a\nb\r\n")
        XCTAssertEqual(IDEMultiBufferLayout.normalized("a\n", like: "a"), "a")
        XCTAssertEqual(IDEMultiBufferLayout.normalized("a\r\n", like: "a"), "a")
        XCTAssertEqual(IDEMultiBufferLayout.normalized("", like: "a\n"), "")
    }

    // MARK: - Edit guard

    /// Runs the guard the way the viewer does: with the text of the lines the edit touches and
    /// the line after them.
    private func allows(_ text: String, _ range: NSRange, _ replacement: String, prefix: String = "// ") -> Bool {
        let units = Array(text.utf16)
        let lines = IDEMultiBufferLines.ranges(units)
        func line(at offset: Int) -> Int {
            lines.firstIndex { $0.location <= offset && offset < NSMaxRange($0) } ?? max(0, lines.count - 1)
        }
        let first = line(at: range.location)
        let last = min(lines.count - 1, line(at: NSMaxRange(range)) + 1)
        let start = lines[first].location
        let end = NSMaxRange(lines[last])
        return IDEMultiBufferLayout.allowsEdit(
            range: range,
            replacement: replacement,
            snippet: IDEMultiBufferLines.string(units, NSRange(location: start, length: end - start)),
            snippetStart: start,
            headerPrefix: prefix
        )
    }

    func testTheGuardLetsBodiesBeEditedButKeepsHeadersWhole() {
        let text = IDEMultiBufferLayout(excerpts: twoExcerpts(), titles: ["A", "B"], headerPrefix: "// ").text
        let ns = text as NSString
        let firstBody = ns.range(of: "a\n").location
        let secondHeader = ns.range(of: "// \(marker) B").location

        XCTAssertTrue(allows(text, NSRange(location: firstBody + 1, length: 0), "Z"), "typing in a body")
        XCTAssertTrue(allows(text, NSRange(location: firstBody, length: 2), ""), "deleting a whole body line")
        XCTAssertTrue(allows(text, NSRange(location: secondHeader, length: 0), "new\n"), "a new line above a header")
        XCTAssertTrue(allows(text, NSRange(location: ns.length, length: 0), "end"), "typing after the last line")

        XCTAssertFalse(allows(text, NSRange(location: firstBody - 1, length: 1), ""), "backspace into the header")
        XCTAssertFalse(allows(text, NSRange(location: secondHeader - 1, length: 1), ""), "joining a body line with the next header")
        XCTAssertFalse(allows(text, NSRange(location: secondHeader + 4, length: 0), "x"), "typing in a header")
        XCTAssertFalse(allows(text, NSRange(location: secondHeader, length: 0), "x"), "text in front of a header")
        XCTAssertFalse(allows(text, NSRange(location: 0, length: 0), "x\n"), "text above the first header")
        XCTAssertFalse(allows(text, NSRange(location: firstBody, length: secondHeader + 2 - firstBody), ""), "deleting across a header")
        XCTAssertFalse(allows(text, NSRange(location: firstBody, length: 0), marker), "typing the marker")
    }

    // MARK: - Saving

    func testLocateFindsTheLinesWhereTheyWereOrWhereTheyMoved() {
        let original = "b\nc\n"
        XCTAssertEqual(IDEMultiBufferSave.locate(original, near: 1, in: "a\nb\nc\nd\n"), 1)
        XCTAssertEqual(IDEMultiBufferSave.locate(original, near: 1, in: "new\na\nb\nc\nd\n"), 2)
        XCTAssertNil(IDEMultiBufferSave.locate(original, near: 1, in: "a\nB\nc\n"), "changed lines")
        XCTAssertNil(IDEMultiBufferSave.locate(original, near: 1, in: "b\nc\nb\nc\n"), "two candidates, neither where they were")
        XCTAssertEqual(IDEMultiBufferSave.locate(original, near: 2, in: "b\nc\nb\nc\n"), 2, "where they were wins")
    }

    func testTheSaveEditReplacesTheExcerptsLines() throws {
        let source = "a\nb\nc\nd\n"
        var excerpt = IDEMultiBufferExcerpt(id: 0, url: fileA, startLine: 1, originalText: "b\nc\n", text: "b\nc\n", marks: [], marksText: "")
        excerpt.text = "B\nnew\nc\n"
        let edit = try XCTUnwrap(IDEMultiBufferSave.edit(for: excerpt, at: 1, in: source))
        XCTAssertEqual(try WorkspaceEdit.apply([edit], to: source), "a\nB\nnew\nc\nd\n")
        XCTAssertEqual(IDEMultiBufferSave.lineDelta(of: excerpt), 1)
    }

    func testTheSaveEditAtTheEndOfAFileWithoutABreak() throws {
        let source = "a\nb\nc"
        var excerpt = IDEMultiBufferExcerpt(id: 0, url: fileA, startLine: 1, originalText: "b\nc", text: "b\nc", marks: [], marksText: "")
        excerpt.text = "b\nC\nd"
        let edit = try XCTUnwrap(IDEMultiBufferSave.edit(for: excerpt, at: 1, in: source))
        XCTAssertEqual(try WorkspaceEdit.apply([edit], to: source), "a\nb\nC\nd")

        excerpt.text = ""
        let removal = try XCTUnwrap(IDEMultiBufferSave.edit(for: excerpt, at: 1, in: source))
        XCTAssertEqual(try WorkspaceEdit.apply([removal], to: source), "a\n")
    }

    func testSavingMovesTheLaterExcerptsOfTheFile() throws {
        let source = numbered(30)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5), hit(fileA, line: 20)], context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "Search", projectRoot: URL(fileURLWithPath: "/project"), excerpts: excerpts)
        var text = session.layout.text
        text = text.replacingOccurrences(of: "line 6\n", with: "line 6\ninserted\ninserted\n")
        XCTAssertTrue(session.takeEdits(from: text))
        XCTAssertTrue(session.isDirty)

        let plan = session.planSave(of: fileA, source: source)
        XCTAssertTrue(plan.conflicts.isEmpty)
        let saved = try WorkspaceEdit.apply(plan.edits, to: source)
        session.didSave(plan)
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(session.excerpts.map(\.startLine), [4, 21])
        // What the session now holds is where it is in the saved file.
        for excerpt in session.excerpts {
            XCTAssertEqual(IDEMultiBufferSave.locate(excerpt.originalText, near: excerpt.startLine, in: saved), excerpt.startLine)
        }
    }

    func testAnExcerptWhoseLinesChangedInTheFileIsAConflict() {
        let source = numbered(10)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5)], context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "Search", projectRoot: nil, excerpts: excerpts)
        XCTAssertTrue(session.takeEdits(from: session.layout.text.replacingOccurrences(of: "line 6", with: "LINE 6")))
        let changed = source.replacingOccurrences(of: "line 5\n", with: "line five\n")
        let plan = session.planSave(of: fileA, source: changed)
        XCTAssertTrue(plan.edits.isEmpty)
        XCTAssertEqual(plan.conflicts, [IDEMultiBufferSession.Conflict(url: fileA, line: 5)])
    }

    func testConflictReviewRejectsStaleDraftSourceAndMissingLines() throws {
        let original = numbered(10)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5)], context: 1) { _ in original }
        let session = IDEMultiBufferSession(title: "Review", projectRoot: nil, excerpts: excerpts)
        let draft = session.layout.text.replacingOccurrences(of: "line 6", with: "draft")
        XCTAssertTrue(session.takeEdits(from: draft))
        let source = original.replacingOccurrences(of: "line 6", with: "external")
        let conflict = try XCTUnwrap(session.planSave(of: fileA, source: source).conflicts.first)
        let review = try XCTUnwrap(session.review(conflict, source: source))
        XCTAssertEqual(review.current, "line 5\nexternal\nline 7\n")
        XCTAssertNil(session.review(conflict, source: numbered(6)))
        XCTAssertNil(session.review(conflict, source: ""))
        XCTAssertFalse(session.resolve(review, as: .keepStaged, source: source + "changed again"))
        session.hasPendingText = true
        XCTAssertFalse(session.resolve(review, as: .useSource, source: source))
        XCTAssertTrue(session.takeEdits(from: draft.replacingOccurrences(of: "draft", with: "later")))
        XCTAssertFalse(session.resolve(review, as: .useSource, source: source))
        XCTAssertTrue(session.excerpts[0].text.contains("later"))
        XCTAssertEqual(session.excerpts[0].originalText, excerpts[0].originalText)
    }

    func testUseSourceIsUndoableAndLeavesOtherStagedEditsAlone() throws {
        let original = numbered(20)
        let hits = [hit(fileA, line: 5), hit(fileB, line: 15)]
        let excerpts = IDEMultiBufferBuilder.excerpts(for: hits, context: 1) { _ in original }
        let session = IDEMultiBufferSession(title: "Review", projectRoot: nil, excerpts: excerpts)
        let draft = session.layout.text.replacingOccurrences(of: "line 6", with: "draft A")
            .replacingOccurrences(of: "line 16", with: "draft B")
        XCTAssertTrue(session.takeEdits(from: draft))
        let source = original.replacingOccurrences(of: "line 6", with: "external")
        session.saveConflicts = session.planSave(of: fileA, source: source).conflicts
        let review = try XCTUnwrap(session.review(try XCTUnwrap(session.saveConflicts.first), source: source))
        XCTAssertTrue(session.resolve(review, as: .useSource, source: source))
        XCTAssertTrue(session.saveConflicts.isEmpty)
        XCTAssertFalse(session.excerpts[0].isDirty)
        XCTAssertTrue(session.excerpts[1].isDirty)
        XCTAssertTrue(session.layout.text.contains("external"))
        XCTAssertNotNil(session.undoEdit())
        XCTAssertTrue(session.layout.text.contains("draft A"))
        XCTAssertTrue(session.layout.text.contains("draft B"))
        XCTAssertTrue(session.planSave(of: fileA, source: source).conflicts.isEmpty)
    }

    func testRefreshFollowsMovedLinesAndRereadsChangedOnes() {
        let source = numbered(10)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5)], context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "Search", projectRoot: nil, excerpts: excerpts)
        XCTAssertTrue(session.refresh(fileA, source: "top\n" + source))
        XCTAssertEqual(session.excerpts[0].startLine, 5)
        XCTAssertTrue(session.refresh(fileA, source: "top\n" + source.replacingOccurrences(of: "line 6", with: "LINE 6")))
        XCTAssertEqual(session.excerpts[0].text, "line 5\nLINE 6\nline 7\n")
        XCTAssertFalse(session.isDirty)
    }

    func testHeadersReadAsCommentsWhenEveryExcerptSharesALanguage() {
        let one = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 0), hit(fileB, line: 0)]) { _ in "x\n" }
        let swift = IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: one)
        XCTAssertEqual(swift.headerPrefix, "// ")
        XCTAssertEqual(swift.languageIdentifier, "swift")

        let mixed = IDEMultiBufferBuilder.excerpts(
            for: [hit(fileA, line: 0), hit(URL(fileURLWithPath: "/project/notes.md"), line: 0)]
        ) { _ in "x\n" }
        let both = IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: mixed)
        // Swift parses the whole text (its comments hide the headers); each excerpt is injected
        // in its own language.
        XCTAssertEqual(both.headerPrefix, "// ")
        XCTAssertEqual(both.languageIdentifier, "swift")
        XCTAssertTrue(both.isMixedLanguage)
        XCTAssertEqual(both.injections.count, 2)
        XCTAssertEqual(both.injections.first?.languageIdentifier, "swift")
        XCTAssertEqual(both.injections.map(\.range), both.layout.bodyRanges)
        XCTAssertTrue(swift.injections.isEmpty)

        let notes = IDEMultiBufferBuilder.excerpts(
            for: [hit(URL(fileURLWithPath: "/project/a.md"), line: 0), hit(URL(fileURLWithPath: "/project/b.md"), line: 0)]
        ) { _ in "x\n" }
        let plain = IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: notes)
        XCTAssertEqual(plain.headerPrefix, "")
        XCTAssertNil(plain.languageIdentifier)
        XCTAssertTrue(plain.injections.isEmpty)
    }

    // MARK: - Folding

    func testEachExcerptFoldsFromItsHeaderToItsLastLine() throws {
        let source = numbered(30)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5), hit(fileA, line: 20), hit(fileB, line: 1)], context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: excerpts)
        let text = session.layout.text
        let descriptors = IDEMultiBufferFoldingProvider.descriptors(
            in: text, headerPrefix: session.headerPrefix, collapsed: [false, true, false]
        )
        XCTAssertEqual(descriptors.map(\.range.start.line), session.layout.headerRows)
        XCTAssertEqual(descriptors.map(\.collapsedByDefault), [false, true, false])
        // The last excerpt's region ends with the text; the others end the row before the next header.
        XCTAssertEqual(descriptors.map(\.range.end.line), [session.layout.headerRows[1] - 1, session.layout.headerRows[2] - 1, 3 + session.layout.headerRows[2]])
        XCTAssertEqual(descriptors.last?.range.end.utf16Offset, (text as NSString).length)
        XCTAssertEqual(descriptors.map(\.placeholder), ["3 lines", "3 lines", "3 lines"])
    }

    func testAnExcerptWithoutBodyLinesHasNoFold() {
        let marker = String(IDEMultiBufferLayout.marker)
        let text = "// \(marker) a:1\n// \(marker) b:1\nbody\n"
        let descriptors = IDEMultiBufferFoldingProvider.descriptors(in: text, headerPrefix: "// ", collapsed: [true, true])
        XCTAssertEqual(descriptors.count, 1)
        XCTAssertEqual(descriptors.first?.range.start.line, 1)
        XCTAssertEqual(descriptors.first?.placeholder, "1 line")
        XCTAssertEqual(descriptors.first?.collapsedByDefault, true)
    }

    func testTheSessionRemembersWhatTheEditorFolded() {
        let source = numbered(40)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5), hit(fileA, line: 30), hit(fileB, line: 3)], context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: excerpts)
        XCTAssertEqual(session.collapsedFlags, [false, false, false])
        session.setCollapsed([true, nil, true])
        XCTAssertEqual(session.collapsedFlags, [true, false, true])
        // nil keeps what was known; false opens.
        session.setCollapsed([false, true, nil])
        XCTAssertEqual(session.collapsedFlags, [false, true, true])
        XCTAssertTrue(session.expandCollapsed([0, 1]))
        XCTAssertEqual(session.collapsedFlags, [false, false, true])
        XCTAssertFalse(session.expandCollapsed([0, 1]))
    }

    func testGrowingAFoldedExcerptOpensIt() {
        let source = numbered(40)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5), hit(fileA, line: 20)], context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: excerpts)
        session.setCollapsed([true, true])
        XCTAssertTrue(session.expand(excerptAt: 0, up: 5, down: 5, source: source))
        XCTAssertEqual(session.collapsedFlags, [false, true])
    }

    func testMergingExcerptsDropsTheFoldOfTheOneThatWentAway() {
        let source = numbered(40)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5), hit(fileA, line: 12)], context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: excerpts)
        session.setCollapsed([true, true])
        XCTAssertTrue(session.expand(excerptAt: 0, up: 0, down: 10, source: source))
        XCTAssertEqual(session.excerpts.count, 1)
        XCTAssertEqual(session.collapsedFlags, [false])
        XCTAssertTrue(session.collapsedExcerptIDs.isEmpty)
    }

    // MARK: - Expanding

    func testExpandingAddsLinesOnBothSidesAndKeepsEditsAndMarks() {
        let source = numbered(30)
        var excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 10)], context: 1) { _ in source }
        excerpts[0].text = excerpts[0].text.replacingOccurrences(of: "line 10", with: "LINE 10")
        let grown = IDEMultiBufferExpansion.expand(excerpts, at: 0, up: 3, down: 2, source: source)
        XCTAssertEqual(grown?.index, 0)
        let excerpt = grown?.excerpts[0]
        XCTAssertEqual(excerpt?.startLine, 6)
        XCTAssertEqual(excerpt?.originalText, (7...14).map { "line \($0)\n" }.joined())
        XCTAssertEqual(excerpt?.text, (7...14).map { $0 == 10 ? "LINE 10\n" : "line \($0)\n" }.joined())
        // The mark still points at "line 11" in the unedited text.
        let marksText = excerpt?.marksText ?? ""
        let mark = excerpt?.marks.first?.range ?? NSRange(location: 0, length: 0)
        XCTAssertEqual((marksText as NSString).substring(with: mark), "line")
        XCTAssertEqual((marksText as NSString).substring(to: mark.location), (7...10).map { "line \($0)\n" }.joined())
    }

    func testExpandingStopsAtTheFileEnds() {
        let source = numbered(5)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 2)], context: 1) { _ in source }
        let grown = IDEMultiBufferExpansion.expand(excerpts, at: 0, up: 5, down: 5, source: source)
        XCTAssertEqual(grown?.excerpts[0].startLine, 0)
        XCTAssertEqual(grown?.excerpts[0].originalText, source)
        XCTAssertNil(IDEMultiBufferExpansion.expand(grown!.excerpts, at: 0, up: 5, down: 5, source: source))
    }

    func testExpandingIntoANeighbourMergesThem() {
        let source = numbered(30)
        let excerpts = IDEMultiBufferBuilder.excerpts(
            for: [hit(fileA, line: 5), hit(fileA, line: 14), hit(fileB, line: 0)],
            context: 1
        ) { _ in source }
        XCTAssertEqual(excerpts.count, 3)
        // Lines 7..12 lie between the two excerpts of A: a step of 5 leaves one line, two merge.
        let once = IDEMultiBufferExpansion.expand(excerpts, at: 1, up: 5, down: 0, source: source)
        XCTAssertEqual(once?.excerpts.count, 3)
        XCTAssertEqual(once?.excerpts[1].startLine, 8)
        let twice = IDEMultiBufferExpansion.expand(once!.excerpts, at: 1, up: 5, down: 0, source: source)
        XCTAssertEqual(twice?.excerpts.count, 2)
        XCTAssertEqual(twice?.index, 0)
        XCTAssertEqual(twice?.excerpts[0].startLine, 4)
        XCTAssertEqual(twice?.excerpts[0].originalText, (5...16).map { "line \($0)\n" }.joined())
        XCTAssertEqual(twice?.excerpts[0].marks.count, 2)
        // B's excerpt is another file: never merged into A's.
        XCTAssertEqual(twice?.excerpts[1].url, fileB)
    }

    func testExpandingDownIntoTheNextExcerptMergesThem() {
        let source = numbered(30)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5), hit(fileA, line: 10)], context: 1) { _ in source }
        XCTAssertEqual(excerpts.count, 2)
        let grown = IDEMultiBufferExpansion.expand(excerpts, at: 0, up: 0, down: 5, source: source)
        XCTAssertEqual(grown?.excerpts.count, 1)
        XCTAssertEqual(grown?.excerpts[0].startLine, 4)
        XCTAssertEqual(grown?.excerpts[0].originalText, (5...12).map { "line \($0)\n" }.joined())
    }

    func testExpandingAnExcerptWhoseLinesAreGoneDoesNothing() {
        let source = numbered(10)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 5)], context: 1) { _ in source }
        XCTAssertNil(IDEMultiBufferExpansion.expand(excerpts, at: 0, up: 2, down: 2, source: "other\n"))
    }

    func testRowLookupFindsAFileLine() {
        let source = numbered(10)
        let excerpts = IDEMultiBufferBuilder.excerpts(for: [hit(fileA, line: 2), hit(fileB, line: 6)], context: 1) { _ in source }
        let session = IDEMultiBufferSession(title: "S", projectRoot: nil, excerpts: excerpts)
        // Rows: 0 header A, 1..3 lines 2..4 of A, 4 header B, 5..7 lines 6..8 of B.
        XCTAssertEqual(session.row(showing: fileA, line: 3), 2)
        XCTAssertEqual(session.row(showing: fileB, line: 7), 6)
        XCTAssertNil(session.row(showing: fileB, line: 3))
        XCTAssertTrue(session.expand(excerptAt: 1, up: 1, down: 0, source: source))
        XCTAssertEqual(session.row(showing: fileB, line: 6), 6)
    }
}
