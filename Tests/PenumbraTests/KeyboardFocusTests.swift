import AppKit
@testable import Penumbra
import XCTest

/// Where the keyboard goes when the palette closes: back to the view that had it when the palette is
/// cancelled, to the editor when a row is chosen.
@MainActor
final class KeyboardFocusTests: XCTestCase {
    private final class FocusableView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    /// An editor beside another view that can have the keyboard, as a sidebar or a terminal is.
    private func makeWindow() -> (window: NSWindow, editor: TextView, sidebar: NSView) { // swiftlint:disable:this large_tuple
        let editor = makeFocusedTextView(text: "x")
        let window = editor.window!
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = root
        let sidebar = FocusableView(frame: CGRect(x: 0, y: 0, width: 100, height: 300))
        editor.frame = CGRect(x: 100, y: 0, width: 300, height: 300)
        root.addSubview(sidebar)
        root.addSubview(editor)
        return (window, editor, sidebar)
    }

    func testCancellingThePaletteReturnsTheKeyboardToTheSidebar() {
        let (window, editor, sidebar) = makeWindow()
        let controller = CommandPaletteController(textView: editor)
        controller.installOverlay(in: window.contentView!)
        window.makeFirstResponder(sidebar)

        controller.presentFindAction()
        window.makeFirstResponder(nil)
        controller.paletteView.onCancel?()

        XCTAssertFalse(controller.isPresented)
        XCTAssertTrue(window.firstResponder === sidebar)
    }

    func testChoosingARowLeavesTheKeyboardInTheEditor() {
        let (window, editor, sidebar) = makeWindow()
        let controller = CommandPaletteController(textView: editor)
        controller.installOverlay(in: window.contentView!)
        window.makeFirstResponder(sidebar)

        controller.presentFindAction()
        controller.dismiss()

        let responder = window.firstResponder as? NSView
        XCTAssertTrue(responder?.isDescendant(of: editor) == true)
    }

    func testAPaletteThatClosesAtOnceNeverTakesTheKeyboard() async {
        let (window, editor, sidebar) = makeWindow()
        let controller = CommandPaletteController(textView: editor)
        controller.installOverlay(in: window.contentView!)
        window.makeFirstResponder(sidebar)

        controller.presentFindAction()
        controller.paletteView.onCancel?()
        // The query field asks for the keyboard one turn after the palette opens.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }

        XCTAssertTrue(window.firstResponder === sidebar)
    }

    func testABookmarkIsNotRestoredToAViewThatIsGone() throws {
        let (window, editor, sidebar) = makeWindow()
        window.makeFirstResponder(sidebar)
        let bookmark = try XCTUnwrap(KeyboardFocusBookmark(window: window))
        window.makeFirstResponder(editor)

        sidebar.isHidden = true
        XCTAssertFalse(bookmark.restore())
        sidebar.isHidden = false
        XCTAssertTrue(bookmark.restore())
        XCTAssertTrue(window.firstResponder === sidebar)
        sidebar.removeFromSuperview()
        XCTAssertFalse(bookmark.restore())
    }

    func testABookmarkOfATextFieldRemembersTheFieldNotItsSharedEditor() throws {
        let (window, editor, _) = makeWindow()
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 90, height: 20))
        window.contentView?.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let bookmark = try XCTUnwrap(KeyboardFocusBookmark(window: window))
        window.makeFirstResponder(editor)
        XCTAssertTrue(bookmark.restore())
        XCTAssertNotNil(field.currentEditor())
    }
}
