import AppKit
import Foundation
@testable import Penumbra
@main struct AuditAX {
    @MainActor static func main() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: -4000, y: -4000, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        let view = TextView(frame: window.contentView!.bounds)
        view.text = "alpha beta"
        window.contentView = view
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()
        let focused = view.focusTextInput()
        print("focus requested: \(focused)")
        print("editor is accessibility element: \(view.isAccessibilityElement())")
        print("editor role: \(String(describing: view.accessibilityRole()))")
        print("editor value: \(String(describing: view.accessibilityValue()))")
        print("editor accessibility children: \(String(describing: view.accessibilityChildren()))")
        func locate(_ node: NSView) -> TextInputView? {
            if let input = node as? TextInputView { return input }
            for child in node.subviews { if let input = locate(child) { return input } }
            return nil
        }
        if let input = locate(view) {
            print("input is accessibility element: \(input.isAccessibilityElement())")
            print("input role: \(String(describing: input.accessibilityRole()))")
            print("input value: \(String(describing: input.accessibilityValue()))")
            print("input label: \(String(describing: input.accessibilityLabel()))")
        } else { print("input not found") }
        let reference = NSTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        reference.string = "alpha beta"
        print("reference is accessibility element: \(reference.isAccessibilityElement())")
        print("reference role: \(String(describing: reference.accessibilityRole()))")
        print("reference value: \(String(describing: reference.accessibilityValue()))")
        window.close()
    }
}
