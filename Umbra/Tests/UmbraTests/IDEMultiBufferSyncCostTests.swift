import AppKit
import Foundation
@_spi(Benchmarks) import Penumbra
@testable import Penumbra
import XCTest
@testable import Umbra

/// What typing in a multibuffer costs, by number of excerpts.
///
/// `IDEHostEditCostTests` counts the window's work around an edit in a single file; nothing counted
/// the multibuffer's own read-back after a typing pause (`IDEMultiBufferViewerView.takeEdits`) or the
/// live mirror into a source editor (`IDEMultiBufferSession.mirrorEdits`). Both ran over the whole
/// multibuffer, so the cost per pause grew with the number of excerpts, not with the edit.
///
/// Every scenario prints one `MBCOST` line (milliseconds are for reading only: a Debug test build
/// is several times slower than Release, so compare the same build before and after a change, and
/// use `PerfHarness` for absolute numbers). The counted values (main-thread buffer copies) are the
/// ones that can be asserted.
@MainActor
final class IDEMultiBufferSyncCostTests: XCTestCase {
    private static let linesPerFile = 400
    private static let typedCharacters = 120
    private static let sizes = [100, 1_000]

    private var sources: [URL: String] = [:]

    private func fileURL(_ index: Int) -> URL {
        URL(fileURLWithPath: "/project/src/File\(index).swift").standardizedFileURL
    }

    private func sourceText(_ index: Int) -> String {
        let url = fileURL(index)
        if let cached = sources[url] { return cached }
        let text = (0 ..< Self.linesPerFile).map { "let value\(index)_\($0) = \($0) // file \(index) line \($0)\n" }.joined()
        sources[url] = text
        return text
    }

    /// `count` excerpts, two per file, five lines each (a hit and two lines of context either side).
    private func makeSession(excerpts count: Int) -> IDEMultiBufferSession {
        var hits: [IDEMultiBufferHit] = []
        for file in 0 ..< count / 2 {
            for line in [50, 200] {
                hits.append(IDEMultiBufferHit(url: fileURL(file), startLine: line, startColumn: 0, endLine: line, endColumn: 4, kind: .match))
            }
        }
        let excerpts = IDEMultiBufferBuilder.excerpts(for: hits, context: 2) { [self] url in
            let name = url.deletingPathExtension().lastPathComponent
            return Int(name.dropFirst("File".count)).map(sourceText)
        }
        return IDEMultiBufferSession(title: "cost", projectRoot: URL(fileURLWithPath: "/project"), excerpts: excerpts)
    }

    private func milliseconds(_ values: [Double], _ percentile: Double) -> String {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return "n/a" }
        let rank = min(sorted.count, max(1, Int((percentile * Double(sorted.count)).rounded(.up)))) - 1
        return String(format: "%.3f", sorted[rank] * 1000)
    }

    private func time(_ body: () -> Void) -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        body()
        return CFAbsoluteTimeGetCurrent() - start
    }

    // MARK: - Typing in the viewer

    /// 120 characters typed into the middle excerpt, each read back as the pause after it would.
    func testReadingTypingBackFromTheViewer() {
        for count in Self.sizes {
            let session = makeSession(excerpts: count)
            let viewer = IDEMultiBufferViewerView(frame: CGRect(x: 0, y: 0, width: 900, height: 700))
            viewer.show(session, preferences: IDEPreferences.shared)
            viewer.layoutSubtreeIfNeeded()
            let middle = count / 2
            let rows = session.layout.text.utf16.count
            viewer.textView.selectedRange = NSRange(location: session.layout.bodyStarts[middle] + 2, length: 0)

            let copiesBefore = viewer.textView.pieceTreeMaterializeCountForBenchmarks
            var inserts: [Double] = []
            var commits: [Double] = []
            for _ in 0 ..< Self.typedCharacters {
                inserts.append(time { viewer.textView.insertText("x") })
                commits.append(time { viewer.commitPendingEdits() })
            }
            let copies = viewer.textView.pieceTreeMaterializeCountForBenchmarks - copiesBefore

            XCTAssertEqual(session.excerpts[middle].text.filter { $0 == "x" }.count, Self.typedCharacters)
            XCTAssertTrue(session.excerpts[middle].isDirty)
            print("MBCOST viewer excerpts=\(count) utf16=\(rows) typed=\(Self.typedCharacters)"
                + " insert_p50_ms=\(milliseconds(inserts, 0.5)) insert_p95_ms=\(milliseconds(inserts, 0.95))"
                + " commit_p50_ms=\(milliseconds(commits, 0.5)) commit_p95_ms=\(milliseconds(commits, 0.95))"
                + " mainBufferCopies=\(copies)")
        }
    }

    // MARK: - The parts of a read-back

    /// What one pause pays for, piece by piece: copying the editor's text, finding the bodies in
    /// it, and laying the excerpts out again.
    func testPartsOfOneReadBack() {
        for count in Self.sizes {
            let session = makeSession(excerpts: count)
            let viewer = IDEMultiBufferViewerView(frame: CGRect(x: 0, y: 0, width: 900, height: 700))
            viewer.show(session, preferences: IDEPreferences.shared)
            viewer.layoutSubtreeIfNeeded()
            let text = session.layout.text
            let originals = session.excerpts.map(\.originalText)
            var copy: [Double] = []
            var bodies: [Double] = []
            var rebuild: [Double] = []
            for _ in 0 ..< 20 {
                copy.append(time { _ = viewer.textView.text })
                bodies.append(time {
                    _ = IDEMultiBufferLayout.bodies(in: text, headerPrefix: session.headerPrefix, originalTexts: originals)
                })
                rebuild.append(time { session.rebuildLayout() })
            }
            print("MBCOST parts excerpts=\(count) textCopy_p50_ms=\(milliseconds(copy, 0.5))"
                + " bodies_p50_ms=\(milliseconds(bodies, 0.5)) rebuildLayout_p50_ms=\(milliseconds(rebuild, 0.5))")
        }
    }

    // MARK: - Live mirror into a source editor

    /// One excerpt's rename mirrored into the open source editor of its file, back and forth.
    func testMirroringAnEditIntoASourceEditor() {
        for count in Self.sizes {
            let session = makeSession(excerpts: count)
            let url = fileURL(0)
            let source = TextView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
            source.setState(TextViewState(text: sourceText(0)))
            source.layoutIfNeeded()

            var mirrored: [Double] = []
            var current = "value0_50"
            for repetition in 0 ..< 20 {
                let next = repetition % 2 == 0 ? "renamed0_50" : "value0_50"
                XCTAssertTrue(session.takeEdits(from: session.layout.text.replacingOccurrences(of: current, with: next)))
                session.rebuildLayout()
                current = next
                var result = false
                mirrored.append(time { result = session.mirrorEdits(to: source, url: url) })
                XCTAssertTrue(result, "repetition \(repetition)")
            }
            XCTAssertTrue(source.text.contains(current))
            print("MBCOST mirror excerpts=\(count) mirror_p50_ms=\(milliseconds(mirrored, 0.5)) mirror_p95_ms=\(milliseconds(mirrored, 0.95))")
        }
    }

    // MARK: - Gutter numbers are not rebuilt, and stay right

    /// The read-back after a pause no longer rebuilds every row's gutter number, which cost more
    /// than the rest of the read-back together in a large multibuffer. That is only right while no
    /// edit touched a line break, so the numbers are checked after typing inside a line, after a
    /// replacement that keeps the row count, and after an Enter.
    func testGutterNumbersStayCorrectAcrossReadBacks() {
        let session = makeSession(excerpts: 40)
        let viewer = IDEMultiBufferViewerView(frame: CGRect(x: 0, y: 0, width: 900, height: 700))
        viewer.show(session, preferences: IDEPreferences.shared)
        viewer.layoutSubtreeIfNeeded()
        let middle = 20

        func assertGutterMatchesLayout(_ step: String, file: StaticString = #filePath, line: UInt = #line) {
            let lines = session.layout.sourceLines
            for (row, number) in lines.enumerated() {
                let text = viewer.textView.gutterAnnotationForTesting(atRow: row)?.text.trimmingCharacters(in: .whitespaces)
                XCTAssertEqual(text, number.map(String.init) ?? "⋯", "\(step): row \(row)", file: file, line: line)
            }
        }
        assertGutterMatchesLayout("opened")

        viewer.textView.selectedRange = NSRange(location: session.layout.bodyStarts[middle] + 2, length: 0)
        for _ in 0 ..< 5 {
            viewer.textView.insertText("x")
            viewer.commitPendingEdits()
        }
        assertGutterMatchesLayout("typed inside a line")

        // Two lines replaced by two others: the same rows, but the editor removed and added line breaks.
        let body = session.layout.bodyRanges[middle]
        let bodyText = (viewer.textView.text as NSString).substring(with: body)
        let firstTwo = (bodyText as NSString).range(of: "\n", options: [], range: NSRange(location: (bodyText as NSString).range(of: "\n").upperBound, length: bodyText.utf16.count - (bodyText as NSString).range(of: "\n").upperBound))
        let replaced = NSRange(location: body.location, length: firstTwo.upperBound)
        viewer.textView.replace(replaced, withText: "first\nsecond\n")
        viewer.commitPendingEdits()
        assertGutterMatchesLayout("two lines replaced by two lines")

        viewer.textView.selectedRange = NSRange(location: session.layout.bodyStarts[middle] + 3, length: 0)
        viewer.textView.insertText("\n")
        viewer.commitPendingEdits()
        assertGutterMatchesLayout("Enter")
    }

    /// The editor compares highlight ranges by id; a mark that did not change must give an equal
    /// range, or every read-back replaces all of them and lays the document out again.
    func testAMarkGivesTheSameHighlightEveryTime() {
        let mark = IDEMultiBufferMark(range: NSRange(location: 12, length: 5), kind: .match)
        XCTAssertEqual(IDEMultiBufferViewerView.highlightedRange(for: mark),
                       IDEMultiBufferViewerView.highlightedRange(for: mark))
        let moved = IDEMultiBufferMark(range: NSRange(location: 13, length: 5), kind: .match)
        XCTAssertNotEqual(IDEMultiBufferViewerView.highlightedRange(for: mark),
                          IDEMultiBufferViewerView.highlightedRange(for: moved))
    }
}
