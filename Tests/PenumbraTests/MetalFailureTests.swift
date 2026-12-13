import AppKit
@testable import Penumbra
import XCTest

@MainActor
final class MetalFailureTests: XCTestCase {
    override func setUp() async throws {
        guard MetalContext.isAvailable else {
            throw XCTSkip("Metal is not available")
        }
    }

    override func tearDown() async throws {
        // `markUnavailable` is process-wide; later tests need Metal back.
        MetalContext.shared.resetFailureForTesting()
    }

    func testAFailureIsReportedOnceAndTurnsRenderingOff() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let textView = TextView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        window.contentView = textView
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        textView.setState(TextViewState(text: "hello\nworld", theme: DefaultTheme()))
        textView.layoutIfNeeded()
        var reasons: [String] = []
        textView.onMetalRenderingFailure = { reasons.append($0) }
        XCTAssertTrue(reasons.isEmpty)
        let canvas = try XCTUnwrap(metalCanvas(in: textView))

        MetalContext.shared.markUnavailable(reason: "test failure")
        for _ in 0..<3 {
            canvas.setNeedsDisplay()
            canvas.presentIfDirtyNow()
            textView.insertText("x")
            textView.layoutIfNeeded()
        }

        XCTAssertEqual(reasons, ["test failure"])
        XCTAssertFalse(textView.isMetalRenderingActive)
        XCTAssertTrue(canvas.isHidden)
    }

    func testAnEditorCreatedAfterAFailureReportsItToALateListener() {
        MetalContext.shared.markUnavailable(reason: "test failure")
        let textView = TextView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        var reasons: [String] = []
        textView.onMetalRenderingFailure = { reasons.append($0) }

        XCTAssertEqual(reasons, ["test failure"])
        XCTAssertFalse(textView.isMetalRenderingActive)
    }

    private func metalCanvas(in root: NSView) -> MetalTextCanvasView? {
        if let canvas = root as? MetalTextCanvasView {
            return canvas
        }
        return root.subviews.lazy.compactMap { self.metalCanvas(in: $0) }.first
    }
}
