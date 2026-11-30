import AppKit
import Foundation
import Penumbra

@main struct Audit {
    @MainActor static func main() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-recovery-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try "before\n".write(to: file, atomically: true, encoding: .utf8)
        let document = try await WorkbenchDocument.load(contentsOf: file)
        let view = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        view.setState(document.pendingState!)
        view.replace(NSRange(location: 0, length: 6), withText: "edited")
        document.pendingState = view.makeCapturedState()
        document.isDirty = true
        let bench = EditorWorkbench()
        bench.openDocument(document)
        let encoded = try JSONEncoder().encode(bench.makeRestorationState())
        let state = try JSONDecoder().decode(EditorRestorationState.self, from: encoded)
        let restored = EditorWorkbench()
        restored.restore(from: state)
        try await restored.reloadFileBackedDocuments()
        let recovered = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        recovered.setState(restored.activePane.selectedDocument!.pendingState!)
        print("file-backed: \(document.isFileBacked)")
        print("live buffer: \(view.text.debugDescription)")
        print("restored buffer: \(recovered.text.debugDescription)")
        print("disk: \((try String(contentsOf: file, encoding: .utf8)).debugDescription)")
    }
}
