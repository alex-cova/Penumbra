import AppKit
import Foundation
import Penumbra

@main struct AuditUnicode {
    @MainActor static func main() {
        let clusters = ["😀", "e\u{301}", "👨‍👩‍👧‍👦", "🇲🇽"]
        for cluster in clusters {
            let view = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
            view.text = "A" + cluster + "B"
            let original = view.text
            view.selectedRange = NSRange(location: ("A" + cluster as NSString).length, length: 0)
            view.deleteBackward()
            let after = view.text
            view.undoManager?.undo()
            let undoOK = view.text == original
            view.undoManager?.redo()
            print("\(cluster.debugDescription) deletion=\(after.debugDescription) undo=\(undoOK) redo=\(view.text == after)")
        }
        let lineView = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        lineView.text = "A\r\nB\nC"
        let lineOriginal = lineView.text
        lineView.selectedRange = NSRange(location: 3, length: 0)
        lineView.deleteBackward()
        let lineAfter = lineView.text
        lineView.undoManager?.undo()
        print("CRLF deletion=\(lineAfter.debugDescription) undo=\(lineView.text == lineOriginal)")
        let view = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        view.text = "A😀B\nC😀D"
        let original = view.text
        view.selectedRanges = [NSRange(location: 3, length: 0), NSRange(location: 8, length: 0)]
        view.deleteBackward()
        let after = view.text
        view.undoManager?.undo()
        let undoOK = view.text == original
        view.undoManager?.redo()
        print("multi deletion=\(after.debugDescription) undo=\(undoOK) redo=\(view.text == after)")
    }
}
