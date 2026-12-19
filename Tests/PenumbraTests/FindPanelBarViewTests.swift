import AppKit
import XCTest
@testable import Penumbra

@MainActor
final class FindPanelBarViewTests: XCTestCase {
    private func layedOut(_ bar: FindPanelBarView, width: CGFloat = 720) -> FindPanelBarView {
        bar.frame = CGRect(x: 0, y: 0, width: width, height: bar.intrinsicContentSize.height)
        bar.layoutSubtreeIfNeeded()
        return bar
    }

    func testReplaceModeAddsASecondRow() {
        let bar = FindPanelBarView()
        let findHeight = bar.intrinsicContentSize.height
        bar.setMode(.replace)
        XCTAssertGreaterThan(bar.intrinsicContentSize.height, findHeight + 20)
        bar.setMode(.find)
        XCTAssertEqual(bar.intrinsicContentSize.height, findHeight)
    }

    func testReplaceFieldIsOnlyShownInReplaceMode() {
        let bar = layedOut(FindPanelBarView())
        XCTAssertNil(bar.subviews.first { $0 is NSButton && ($0 as? NSButton)?.attributedTitle.string == "Replace" }.flatMap { $0.isHidden ? nil : $0 })
        bar.setMode(.replace)
        _ = layedOut(bar)
        let replace = bar.subviews.compactMap { $0 as? NSButton }.first { $0.attributedTitle.string == "Replace" }
        XCTAssertEqual(replace?.isHidden, false)
    }

    func testDisclosureButtonTogglesTheModeAndReportsIt() throws {
        let bar = layedOut(FindPanelBarView())
        var modes: [FindPanelMode] = []
        bar.onModeChanged = { modes.append($0) }
        let chevron = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Show Replace" })

        chevron.performClick(nil)
        XCTAssertEqual(bar.mode, .replace)
        chevron.performClick(nil)
        XCTAssertEqual(bar.mode, .find)
        XCTAssertEqual(modes, [.replace, .find])
    }

    func testOptionsSitInsideTheFindFieldAndAreReported() throws {
        let bar = layedOut(FindPanelBarView())
        var words: [Bool] = []
        bar.onWholeWordChanged = { words.append($0) }
        let wholeWord = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Whole Word" })

        wholeWord.performClick(nil)
        wholeWord.performClick(nil)

        XCTAssertEqual(words, [true, false])
        // Drawn over the find field, not beside it.
        let field = bar.findField.superview!.frame
        XCTAssertTrue(field.contains(wholeWord.frame), "\(field) should contain \(wholeWord.frame)")
        XCTAssertLessThanOrEqual(bar.findField.frame.maxX, wholeWord.frame.minX - 1 + 0.001 + field.width)
    }

    func testNarrowBarKeepsEveryControlInsideItsBounds() {
        let bar = FindPanelBarView()
        bar.setMode(.replace)
        _ = layedOut(bar, width: 520)
        for view in bar.subviews where !view.isHidden && view.frame != .zero {
            XCTAssertGreaterThanOrEqual(view.frame.minX, 0, "\(view)")
            XCTAssertLessThanOrEqual(view.frame.maxX, bar.bounds.width + 0.5, "\(view)")
        }
    }

    func testReturnInReplaceFieldReplacesOnlyWhenThereAreMatches() {
        let bar = FindPanelBarView()
        var replaced = 0
        bar.onReplace = { replaced += 1 }
        let command = #selector(NSResponder.insertNewline(_:))

        XCTAssertTrue(bar.control(bar.replaceField, textView: NSTextView(), doCommandBy: command))
        XCTAssertEqual(replaced, 0)
        bar.hasMatches = true
        XCTAssertTrue(bar.control(bar.replaceField, textView: NSTextView(), doCommandBy: command))
        XCTAssertEqual(replaced, 1)
    }
}
