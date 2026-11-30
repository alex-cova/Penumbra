import AppKit
import Foundation
import Penumbra
@main struct AuditPair {
    @MainActor static func main() {
        let view = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        view.text = "a\nb"
        view.characterPairs = [BasicCharacterPair(leading: "(", trailing: ")", kind: .bracket)]
        view.selectedRanges = [NSRange(location: 1, length: 0), NSRange(location: 3, length: 0)]
        print("before selections: \(view.selectedRanges)")
        view.insertText("(")
        print("text: \(view.text.debugDescription)")
        print("selections: \(view.selectedRanges)")
        view.insertText("X")
        print("after next character: \(view.text.debugDescription)")
        view.undoManager?.undo()
        print("after undo: \(view.text.debugDescription), selections: \(view.selectedRanges)")
    }
}
