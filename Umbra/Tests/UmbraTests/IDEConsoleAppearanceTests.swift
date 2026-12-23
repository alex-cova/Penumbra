import AppKit
import JavaIntelligence
import XCTest
@testable import Umbra

/// The Run, Project and Debug consoles follow a colour scheme change while they are open, and the
/// reader's selection stays.
@MainActor
final class IDEConsoleAppearanceTests: XCTestCase, @unchecked Sendable {
    private var savedScheme: IDEUIColorScheme!
    private var textView: NSTextView!

    override func setUp() {
        MainActor.assumeIsolated {
            savedScheme = IDEThemeStore.shared.scheme
            IDEThemeStore.shared.setScheme(IDEUmbraUIColorScheme.shared)
            textView = NSTextView()
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated { IDEThemeStore.shared.setScheme(savedScheme) }
    }

    private func color(of text: String, file: StaticString = #filePath, line: UInt = #line) -> NSColor? {
        let range = (textView.string as NSString).range(of: text)
        guard range.location != NSNotFound else {
            XCTFail("\(text) is not shown", file: file, line: line)
            return nil
        }
        return textView.textStorage?.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
    }

    /// Renders, switches to the light scheme, renders again; the text and the selection must stay.
    private func switchScheme(_ render: () -> Void) {
        render()
        let before = textView.string
        textView.setSelectedRange(NSRange(location: 1, length: 3))
        let dark = IDEAppearance.NSToken.foreground
        IDEThemeStore.shared.setScheme(IDEUmbraLightUIColorScheme.shared)
        XCTAssertNotEqual(dark, IDEAppearance.NSToken.foreground, "the two schemes must differ for this test to mean anything")
        render()
        XCTAssertEqual(textView.string, before)
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 1, length: 3))
        XCTAssertEqual(textView.backgroundColor, IDEAppearance.NSToken.editor)
    }

    func testRunConsole() {
        var log = IDERunConsoleLog()
        log.append("plain\n", stream: .stdout)
        log.append("broken\n", stream: .stderr)
        log.append("typed\n", stream: .input)
        log.append("finished\n", stream: .note)
        let coordinator = IDERunConsoleView.Coordinator()
        coordinator.textView = textView
        switchScheme {
            coordinator.render(log, fontName: "Menlo", fontSize: 12, fullReplace: coordinator.lastGeneration != log.generation)
        }
        XCTAssertEqual(color(of: "plain"), IDEAppearance.NSToken.foreground)
        XCTAssertEqual(color(of: "broken"), IDEAppearance.NSToken.error)
        XCTAssertEqual(color(of: "typed"), IDEAppearance.NSToken.accent)
        XCTAssertEqual(color(of: "finished"), IDEAppearance.NSToken.muted)
    }

    func testProjectConsoleWithDroppedLines() {
        var log = IDEProjectConsoleLog()
        log.reset()
        for index in 0 ..< IDEProjectConsoleLog.maxLines + 5 {
            log.appendProcessLine(GradleOutputLine(stream: index.isMultiple(of: 2) ? .stdout : .stderr, text: "line \(index)."))
        }
        log.appendNote("finished")
        let coordinator = IDEProjectConsoleView.Coordinator()
        coordinator.textView = textView
        switchScheme {
            coordinator.render(log, fontName: "Menlo", fontSize: 12, fullReplace: coordinator.lastRunID != log.runID)
        }
        XCTAssertGreaterThan(log.droppedCount, 0)
        XCTAssertEqual(color(of: "earlier line"), IDEAppearance.NSToken.muted)
        XCTAssertEqual(color(of: "line 1000."), IDEAppearance.NSToken.foreground)
        XCTAssertEqual(color(of: "line 1001."), IDEAppearance.NSToken.error)
        XCTAssertEqual(color(of: "finished"), IDEAppearance.NSToken.muted)
    }

    func testDebugConsoleWithNothingNewToAppend() {
        let log = IDEDebugConsoleLog()
        log.append(stream: .out, text: "plain", partial: false)
        log.append(stream: .err, text: "broken", partial: false)
        log.append(stream: .log, text: "logged", partial: false)
        let coordinator = IDEDebugConsoleView.Coordinator()
        coordinator.textView = textView
        switchScheme {
            coordinator.render(log, fontName: "Menlo", fontSize: 12, fullReplace: coordinator.lastRunID != log.runID)
        }
        XCTAssertEqual(color(of: "plain"), IDEAppearance.NSToken.foreground)
        XCTAssertEqual(color(of: "broken"), IDEAppearance.NSToken.error)
        XCTAssertEqual(color(of: "logged"), IDEAppearance.NSToken.accent)
    }
}
