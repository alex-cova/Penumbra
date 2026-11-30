import AppKit
import Foundation
import Penumbra
import EditorIntelligence

@main struct AuditSearch {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-search-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("example.txt")
        try "baseline\n".write(to: file, atomically: true, encoding: .utf8)
        let document = try await WorkbenchDocument.load(contentsOf: file)
        let view = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        view.setState(document.pendingState!)
        view.replace(NSRange(location: 0, length: 8), withText: "unsavedneedle")
        let controller = EditorIntelligenceController(textView: view, completionEngine: CompletionEngine(providers: []), hoverEngine: HoverEngine(providers: []), diagnosticEngine: DiagnosticEngine(providers: []))
        let before = await controller.searchProject("unsavedneedle", in: root)
        try view.text.write(to: file, atomically: true, encoding: .utf8)
        let after = await controller.searchProject("unsavedneedle", in: root)
        view.replace(NSRange(location: 0, length: 13), withText: "removed")
        let stale = await controller.searchProject("unsavedneedle", in: root)
        print("project matches after removing term only in buffer: \(stale.count)")
        print("live buffer: \(view.text.debugDescription)")
        print("project matches before save: \(before.count)")
        print("project matches after save: \(after.count)")
    }
}
