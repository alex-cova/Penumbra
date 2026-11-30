import AppKit
import Foundation
@testable import Penumbra
@main struct AuditFindPanel {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-find-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let text = "START" + String(repeating: "a", count: 1_200_000) + "END"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let doc = try await WorkbenchDocument.load(contentsOf: file)
        let window = NSWindow(contentRect: CGRect(x: -4000, y: -4000, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        let view = TextView(frame: window.contentView!.bounds)
        window.contentView = view
        view.setState(doc.pendingState!)
        view.showFindPanel()
        func findPanel(_ node: NSView) -> FindPanelBarView? {
            if let panel = node as? FindPanelBarView { return panel }
            for child in node.subviews { if let panel = findPanel(child) { return panel } }
            return nil
        }
        guard let panel = findPanel(view) else { fatalError("find panel not in editor view") }
        panel.usesRegularExpression = true
        panel.onUsesRegularExpressionChanged?(true)
        panel.onFindTextChanged?("START")
        try await Task.sleep(for: .seconds(1))
        print("file-backed: \(view.isFileBacked)")
        print("short regex label: \(panel.matchLabelText)")
        panel.onFindTextChanged?("(?s)START.*END")
        try await Task.sleep(for: .seconds(2))
        print("long regex label: \(panel.matchLabelText)")
        window.close()
    }
}
