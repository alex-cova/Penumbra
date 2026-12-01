@preconcurrency import AppKit
import XCTest
@testable import Penumbra

/// `applyColorShift` patches a line's cached attributed string in place. For a line held whole,
/// the patched string must come out exactly as long as the line; a stale cache fails that and the
/// line is rebuilt instead of keeping wrong glyphs on screen.
final class LineControllerColorShiftGuardTests: XCTestCase, LineControllerStorageDelegate, LineControllerDelegate {
    func lineControllerStorage(_ storage: LineControllerStorage, didCreate lineController: LineController) {
        lineController.delegate = self
        lineController.constrainingWidth = 320
    }

    func lineSyntaxHighlighter(for lineController: LineController) -> LineSyntaxHighlighter? {
        PlainTextSyntaxHighlighter()
    }

    func lineControllerDidInvalidateLineWidthDuringAsyncSyntaxHighlight(_ lineController: LineController) {}

    func lineControllerDidRefreshDisplayedLineFragments(_ lineController: LineController) {}

    private func makeFirstLineController(_ text: String) -> (LineController, StringView, LineManager) {
        let stringView = StringView(string: text)
        let lineManager = LineManager(stringView: stringView)
        lineManager.rebuild()
        let factory = LineControllerFactory(
            stringView: stringView,
            highlightService: HighlightService(lineManager: lineManager),
            invisibleCharacterConfiguration: InvisibleCharacterConfiguration()
        )
        let storage = LineControllerStorage(stringView: stringView, lineControllerFactory: factory)
        storage.delegate = self
        let line = lineManager.line(atRow: 0)
        let controller = storage.getOrCreateLineController(for: line)
        controller.prepareToDisplayString(toLocation: line.data.totalLength, syntaxHighlightAsynchronously: false)
        return (controller, stringView, lineManager)
    }

    func testAShortLineAcceptsAnEditThatMatchesItsText() {
        let (controller, stringView, lineManager) = makeFirstLineController("hello\nnext")
        _ = TextEditHelper(stringView: stringView, lineManager: lineManager, lineEndings: .lf)
            .replaceText(in: NSRange(location: 5, length: 0), with: "X")
        XCTAssertTrue(controller.applyColorShift(replacing: NSRange(location: 5, length: 0), with: "X"))
        XCTAssertEqual(controller.attributedString?.string, "helloX\n")
    }

    func testAShortLineRefusesAnEditToAStaleCache() {
        let (controller, stringView, lineManager) = makeFirstLineController("hello\nnext")
        // The line changes without the controller hearing about it.
        _ = TextEditHelper(stringView: stringView, lineManager: lineManager, lineEndings: .lf)
            .replaceText(in: NSRange(location: 5, length: 0), with: " world")
        _ = TextEditHelper(stringView: stringView, lineManager: lineManager, lineEndings: .lf)
            .replaceText(in: NSRange(location: 11, length: 0), with: "X")
        XCTAssertFalse(controller.applyColorShift(replacing: NSRange(location: 5, length: 0), with: "X"))
        XCTAssertEqual(controller.attributedString?.string, "hello\n", "the stale string is left for a rebuild")
    }
}
