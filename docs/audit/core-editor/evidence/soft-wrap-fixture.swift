import AppKit
import Foundation
import Penumbra
@main struct AuditWrap {
    @MainActor static func main() {
        let view = TextView(frame: CGRect(x: 0, y: 0, width: 220, height: 400))
        view.text = String(repeating: "word ", count: 80) + "\nsecond line"
        view.isLineWrappingEnabled = false
        view.layoutSubtreeIfNeeded()
        let noWrapY = view.yPosition(ofLine: 2)
        view.isLineWrappingEnabled = true
        view.layoutSubtreeIfNeeded()
        let wrapY = view.yPosition(ofLine: 2)
        print("first line UTF-16 units: \((String(repeating: "word ", count: 80) as NSString).length)")
        print("second line Y without wrapping: \(noWrapY)")
        print("second line Y with wrapping: \(wrapY)")
        print("wrapping increases height: \(wrapY > noWrapY)")
    }
}
