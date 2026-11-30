import AppKit
import Foundation
import Penumbra
@_silgen_name("tree_sitter_javascript") func javascript() -> OpaquePointer
@main struct AuditComment {
    @MainActor static func main() {
        let text = "const open = \"/*\";\nlet x = 1;\nconst close = \"*/\";\n"
        let language = TreeSitterLanguage(javascript(), lineCommentPrefix: "//", blockCommentDelimiters: .cStyle)
        let view = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        view.setState(TextViewState(text: text, theme: DefaultTheme(), language: language))
        view.selectedRange = NSRange(location: (text as NSString).range(of: "x = 1").location, length: 0)
        view.toggleBlockComment()
        print("before: \(text.debugDescription)")
        print("after: \(view.text.debugDescription)")
        view.undoManager?.undo()
        print("undo restores: \(view.text == text)")
    }
}
