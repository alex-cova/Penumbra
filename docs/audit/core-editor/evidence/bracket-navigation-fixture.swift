import AppKit
import Foundation
import Penumbra
@_silgen_name("tree_sitter_javascript") func javascript() -> OpaquePointer
@main struct AuditBracket {
    @MainActor static func main() {
        let text = "func f() { print(\"}\") }"
        let view = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        let language = TreeSitterLanguage(javascript(), lineCommentPrefix: "//", blockCommentDelimiters: .cStyle)
        view.setState(TextViewState(text: text, theme: DefaultTheme(), language: language))
        let source = text as NSString
        let open = source.range(of: "{").location
        let stringClose = source.range(of: "}").location
        let actualClose = source.range(of: "}", options: .backwards).location
        view.selectedRange = NSRange(location: open + 1, length: 0)
        let handled = view.perform(EditorActionID("goToMatchingBracket"))
        print("handled: \(handled)")
        print("caret after navigation: \(view.selectedRange.location)")
        print("string brace: \(stringClose), structural brace: \(actualClose)")
    }
}
