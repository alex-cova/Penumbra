@preconcurrency import AppKit
import XCTest
@testable import Penumbra

@MainActor
final class IndentGuideViewTests: XCTestCase {
    private func makeView(_ text: String, guides: Bool = true) -> TextView {
        let textView = makeFocusedTextView(text: text)
        textView.indentStrategy = .space(length: 4)
        textView.showsIndentGuides = guides
        textView.layoutIfNeeded()
        return textView
    }

    private func frames(_ textView: TextView) -> [CGRect] {
        let manager = textView.layoutManagerForTesting
        let view = manager.indentGuideView
        return view.guideFrames(clip: CGRect(x: 0, y: 0, width: 400, height: 300))
    }

    func testNestedBlocksGetOneGuidePerLevel() {
        let textView = makeView("a\n    b\n        c\n    d\ne\n")
        let found = frames(textView)
        XCTAssertEqual(found.count, 2, "level 1 spans b..d, level 2 spans c: \(found)")
        XCTAssertNotEqual(found[0].minX, found[1].minX)
        let level1 = found.min { $0.minX < $1.minX }!, level2 = found.max { $0.minX < $1.minX }!
        XCTAssertGreaterThan(level1.height, level2.height)
    }

    func testOffByDefault() {
        let textView = makeView("a\n    b\n", guides: false)
        XCTAssertTrue(textView.layoutManagerForTesting.indentGuideView.isHidden)
    }

    func testAnEditChangesTheGuides() {
        let textView = makeView("a\n    b\n")
        XCTAssertEqual(frames(textView).count, 1)
        textView.replace(NSRange(location: 2, length: 4), withText: "")
        textView.layoutIfNeeded()
        XCTAssertEqual(frames(textView).count, 0)
    }
}
