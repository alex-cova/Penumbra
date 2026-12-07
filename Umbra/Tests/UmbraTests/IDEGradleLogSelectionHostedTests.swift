import AppKit
import JavaIntelligence
import SwiftUI
import XCTest
@testable import Umbra

/// The Gradle console through a real window: a selection that starts on one 16 KiB page, continues
/// onto the next with the keyboard, copies as exact text and survives new output.
@MainActor
final class IDEGradleLogSelectionHostedTests: XCTestCase {
    func testASelectionExtendsAcrossPagesCopiesExactlyAndSurvivesNewOutput() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UMBRA_UI_TESTS"] == "1", "Requires the window server")
        let workspace = IDEWorkspace()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let log = try GradleSessionLog(directory: directory)
        var data = Data()
        for number in 0..<4_000 {
            let line = Data("line \(String(format: "%05d", number)) é ünïcode \(number % 7 == 0 ? "stderr" : "stdout")\n".utf8)
            data += line
            try log.append(line, stream: .stdout)
        }
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 900, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: IDEGradleLogView(
            log: log, notes: [], fontName: "Menlo", fontSize: 12, isVisible: true
        ).environment(workspace))
        window.orderFront(nil)
        let savedClipboard = NSPasteboard.general.string(forType: .string)
        defer {
            window.close()
            window.contentView = nil
            workspace.teardown()
            try? FileManager.default.removeItem(at: directory)
            NSPasteboard.general.clearContents()
            if let savedClipboard { NSPasteboard.general.setString(savedClipboard, forType: .string) }
        }

        let textView = try await waitFor("the tail page") { self.textView(in: window.contentView).flatMap { $0.string.isEmpty ? nil : $0 } }
        var hooks = try XCTUnwrap(textView.byteSelection)

        // Step back one page, then select its last two lines the way a drag would.
        hooks.onPage(false)
        let tailStart = hooks.pageBytes.lowerBound
        try await waitFor("the earlier page") { textView.byteSelection.flatMap { $0.pageBytes.upperBound == tailStart ? true : nil } }
        hooks = try XCTUnwrap(textView.byteSelection)
        let pageEnd = hooks.pageBytes.upperBound
        let text = textView.string as NSString
        let lastBreak = text.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: text.length - 1)).location
        let previousBreak = text.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: lastBreak)).location
        textView.setSelectedRange(NSRange(location: previousBreak + 1, length: text.length - previousBreak - 1))
        let first = try XCTUnwrap(hooks.selection)
        XCTAssertEqual(first.range.upperBound, pageEnd)
        XCTAssertEqual(data[Int(first.range.lowerBound) - 1], 0x0A, "the selection starts at a line start")

        // Shift-down at the end of the page loads the next one and extends into it.
        textView.moveDownAndModifySelection(nil)
        let page = try await waitFor("the next page") {
            textView.byteSelection.flatMap { $0.pageBytes.lowerBound == pageEnd ? $0 : nil }
        }
        let extended = try await waitFor("the extended selection") {
            page.selection.flatMap { $0.range.upperBound > pageEnd ? $0 : nil }
        }
        let firstLineEnd = UInt64(data[Int(pageEnd)...].firstIndex(of: 0x0A)! + 1)
        XCTAssertEqual(extended.range, first.range.lowerBound..<firstLineEnd)
        XCTAssertLessThan(extended.range.lowerBound, pageEnd)
        XCTAssertGreaterThan(extended.range.upperBound, pageEnd)

        // Copy decodes exactly those bytes, from both pages.
        NSPasteboard.general.clearContents()
        textView.copy(nil)
        let copied = try await waitFor("the copied text") { NSPasteboard.general.string(forType: .string) }
        XCTAssertEqual(copied, String(decoding: data[Int(extended.range.lowerBound)..<Int(extended.range.upperBound)], as: UTF8.self))

        // New output moves neither the selection nor its highlight.
        let highlighted = textView.selectedRange()
        try log.append(Data("late output\n".utf8), stream: .stderr)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(textView.byteSelection?.selection, extended)
        XCTAssertEqual(textView.selectedRange(), highlighted)

        // Select All takes the whole log as it is, however many pages it spans.
        textView.selectAll(nil)
        XCTAssertEqual(textView.byteSelection?.selection, IDEGradleLogSelection.all(of: log.snapshot.bytes))
    }

    private func textView(in view: NSView?) -> IDEReadOnlyLogTextView? {
        guard let view else { return nil }
        if let found = view as? IDEReadOnlyLogTextView { return found }
        return view.subviews.lazy.compactMap { self.textView(in: $0) }.first
    }

    @discardableResult
    private func waitFor<T>(_ what: String, _ probe: () -> T?) async throws -> T {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            if let value = probe() { return value }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for \(what)")
        throw CancellationError()
    }
}
