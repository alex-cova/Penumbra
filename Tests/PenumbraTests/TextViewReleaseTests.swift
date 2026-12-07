import AppKit
import XCTest
@testable import Penumbra

/// Closing an editor releases what it holds: the text, the line index, the views and the GPU buffers.
@MainActor
final class TextViewReleaseTests: XCTestCase {
    private struct Weak { weak var object: AnyObject? }

    private func assertReleasesInputView(window useWindow: Bool, metal: Bool, file: StaticString = #filePath, line: UInt = #line) {
        var view = Weak()
        var input = Weak()
        autoreleasepool {
            let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
            let textView = TextView(frame: frame)
            textView.isMetalRenderingEnabled = metal
            textView.text = String(repeating: "let value = 1\n", count: 200)
            view.object = textView
            input.object = textView.textInputViewForTesting
            if useWindow {
                let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = textView
                window.makeKeyAndOrderFront(nil)
                textView.layoutIfNeeded()
                textView.selectedRange = NSRange(location: 4, length: 5)
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                window.contentView = nil
                window.close()
            }
        }
        let deadline = Date().addingTimeInterval(3)
        while input.object != nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertNil(view.object, "the text view", file: file, line: line)
        XCTAssertNil(input.object, "the input view, which holds the document", file: file, line: line)
    }

    func testAnEditorThatWasNeverShownIsReleased() {
        assertReleasesInputView(window: false, metal: false)
    }

    func testAClosedEditorIsReleased() {
        assertReleasesInputView(window: true, metal: false)
    }

    func testAClosedMetalEditorIsReleased() {
        assertReleasesInputView(window: true, metal: true)
    }
}
