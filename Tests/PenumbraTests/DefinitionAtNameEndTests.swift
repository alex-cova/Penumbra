import AppKit
import EditorIntelligence
import XCTest
@testable import Penumbra

/// Go to Definition with the caret just past a name (`widget|;`, `apply|(`) asks about that name, as
/// IntelliJ does. A caret in white space, and the other kinds of navigation, ask where the caret is.
@MainActor
final class DefinitionAtNameEndTests: XCTestCase {
    private final class RecordingProvider: NavigationProvider, @unchecked Sendable {
        let name = "Recording"
        private let lock = NSLock()
        private var seen: [Int] = []
        var offsets: [Int] { lock.withLock { seen } }

        func provide(context: NavigationContext) async -> NavigationResult? {
            lock.withLock { seen.append(context.cursor.position.utf16Offset) }
            return nil
        }
    }

    /// The offset the providers were asked about for a caret at `caret`.
    private func askedOffset(in text: String, caret: Int, kind: NavigationKind = .definition) async throws -> Int? {
        let provider = RecordingProvider()
        let textView = TextView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        textView.theme = DefaultTheme()
        textView.text = text
        textView.selectedRange = NSRange(location: caret, length: 0)
        let controller = EditorIntelligenceController(
            textView: textView,
            completionEngine: CompletionEngine(providers: [], debounceInterval: 0),
            hoverEngine: HoverEngine(providers: []),
            diagnosticEngine: DiagnosticEngine(providers: []),
            navigationEngine: NavigationEngine(providers: [provider])
        )
        let finished = expectation(description: "navigation finished")
        controller.onNavigationSearchFinished = { _ in finished.fulfill() }
        // The controller learns its document a moment after it is made; until then `navigate` declines.
        let deadline = ContinuousClock.now + .seconds(10)
        while !controller.navigate(kind: kind) {
            guard ContinuousClock.now < deadline else {
                XCTFail("the controller never had a document")
                return nil
            }
            await Task.yield()
        }
        await fulfillment(of: [finished], timeout: 10)
        return provider.offsets.first
    }

    func testACaretJustPastANameAsksAboutTheName() async throws {
        let beforeSemicolon = try await askedOffset(in: "use widget;", caret: 10)
        XCTAssertEqual(beforeSemicolon, 9)
        let beforeParenthesis = try await askedOffset(in: "apply(x)", caret: 5)
        XCTAssertEqual(beforeParenthesis, 4)
        let endOfFile = try await askedOffset(in: "widget", caret: 6)
        XCTAssertEqual(endOfFile, 5)
    }

    func testACaretInsideOrBeforeANameIsNotMoved() async throws {
        let inside = try await askedOffset(in: "use widget;", caret: 6)
        XCTAssertEqual(inside, 6)
        let start = try await askedOffset(in: "widget", caret: 0)
        XCTAssertEqual(start, 0)
        let afterSemicolon = try await askedOffset(in: "use widget; ", caret: 11)
        XCTAssertEqual(afterSemicolon, 11)
    }

    func testOtherKindsAskWhereTheCaretIs() async throws {
        let offset = try await askedOffset(in: "use widget;", caret: 10, kind: .typeDefinition)
        XCTAssertEqual(offset, 10)
    }
}
