import XCTest
@testable import Umbra

/// The Markdown commands' routing, over a recording host with no editor.
@MainActor
final class IDEPreviewControllerTests: XCTestCase {
    private final class FakeHost: IDEPreviewHost {
        var activePaneHost: IDEEditorPaneHost?
        var statusLanguage = "markdown"
        var activeDocumentName: String?
        let preferences = IDEPreferences.shared
        let notifications = IDENotificationCenter()
        var swiftToggles = 0
        var markdownToggles = 0
        var focuses = 0

        func toggleSwiftUIPreview() { swiftToggles += 1 }
        func performMarkdownPreviewToggle() { markdownToggles += 1 }
        func focusActiveEditor() { focuses += 1 }
    }

    private var host: FakeHost!
    private var previews: IDEPreviewController!

    override func setUp() async throws {
        host = FakeHost()
        previews = IDEPreviewController()
        previews.attach(host: host)
    }

    func testThePlayButtonOfASwiftFileIsTheCanvas() {
        host.statusLanguage = "swift"
        previews.toggleMarkdown()

        XCTAssertEqual(host.swiftToggles, 1)
        XCTAssertEqual(host.markdownToggles, 0)
    }

    func testOtherFilesToggleTheEditorsPreview() {
        previews.toggleMarkdown()

        XCTAssertEqual(host.markdownToggles, 1)
    }

    func testNoEditorInFrontShowsNothingOn() {
        previews.isMarkdownVisible = true
        previews.isCSVTableVisible = true

        previews.sync(with: nil)

        XCTAssertFalse(previews.isMarkdownVisible)
        XCTAssertFalse(previews.isCSVTableVisible)
    }
}
