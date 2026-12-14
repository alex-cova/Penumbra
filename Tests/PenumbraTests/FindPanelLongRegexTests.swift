import AppKit
import XCTest
@testable import Penumbra

/// The find bar on a file-backed buffer with a regex match longer than a search window (audit:
/// `docs/audit/core-editor/evidence/regex-find-panel-fixture.swift`, which showed `0/0`). Drives the
/// bar's own callbacks, as typing in its field does.
@MainActor
final class FindPanelLongRegexTests: XCTestCase {
    private var window: NSWindow?
    private var file: URL?

    override func tearDown() async throws {
        await MainActor.run {
            window?.close()
            window = nil
            if let file { try? FileManager.default.removeItem(at: file) }
            file = nil
        }
        try await super.tearDown()
    }

    private func panel(in node: NSView) -> FindPanelBarView? {
        if let panel = node as? FindPanelBarView { return panel }
        for child in node.subviews { if let found = panel(in: child) { return found } }
        return nil
    }

    private func makeFileBackedView(_ text: String) async throws -> (TextView, FindPanelBarView) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("long-regex-\(UUID().uuidString).txt")
        file = url
        try text.write(to: url, atomically: true, encoding: .utf8)
        let document = try await WorkbenchDocument.load(contentsOf: url)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        self.window = window
        let view = TextView(frame: window.contentView!.bounds)
        window.contentView = view
        view.setState(try XCTUnwrap(document.pendingState))
        XCTAssertTrue(view.isFileBacked)
        view.showFindPanel()
        let bar = try XCTUnwrap(panel(in: view))
        bar.usesRegularExpression = true
        bar.onUsesRegularExpressionChanged?(true)
        return (view, bar)
    }

    private func waitForLabel(_ bar: FindPanelBarView, _ expected: String) async {
        let deadline = Date().addingTimeInterval(10)
        while bar.matchLabelText != expected, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(bar.matchLabelText, expected)
    }

    /// 20,000 lines of 60 characters: a 1.2 MB match across lines, as in a real source file. (One
    /// 1.2-million-character line is the engine tests' case; laying out that line once it is
    /// selected takes minutes in a Debug build and is not what this checks.)
    func testALongMatchOnAFileBackedBufferIsCountedAndSelected() async throws {
        let line = String(repeating: "a", count: 59) + "\n"
        let text = "START\n" + String(repeating: line, count: 20_000) + "END"
        let (view, bar) = try await makeFileBackedView(text)
        bar.onFindTextChanged?("START")
        await waitForLabel(bar, "1/1")
        bar.onFindTextChanged?("(?s)START.*END")
        let whole = NSRange(location: 0, length: (text as NSString).length)
        let deadline = Date().addingTimeInterval(10)
        while view.selectedRange != whole, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(view.selectedRange, whole)
        // The match is selected before the count finishes, which reads "1/1+" until then.
        await waitForLabel(bar, "1/1")
        XCTAssertNil(bar.matchLabelNotice)
    }

    func testABufferPastTheWholeTextLimitSaysTheCountMayBeIncomplete() async throws {
        let text = "START" + String(repeating: "a", count: 1_200_000) + "END"
        let (_, bar) = try await makeFileBackedView(text)
        // The search task the bar starts inherits the limits bound here (the scheduler carries them
        // across its detached hop), so nothing outside this test sees the small limit.
        var limits = FindSearchLimits.standard
        limits.regexContiguousLimitUTF16 = 1024
        await FindSearchEngine.withLimits(limits) {
            bar.onFindTextChanged?("(?s)START.*END")
            await waitForLabel(bar, "0/0?")
        }
        XCTAssertEqual(bar.matchLabelNotice, FindSearchEngine.windowedRegexNotice)
    }
}
