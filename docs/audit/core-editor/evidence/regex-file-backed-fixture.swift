import AppKit
import Foundation
@testable import Penumbra
@main struct AuditFileRegex {
    @MainActor static func main() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-regex-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let text = "START" + String(repeating: "a", count: 1_200_000) + "END"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let document = try await WorkbenchDocument.load(contentsOf: file)
        let view = TextView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        view.setState(document.pendingState!)
        let options = FindSearchOptions(query: "(?s)START.*END", matchCase: true, useRegex: true)
        let result = FindSearchEngine.search(options: options, in: view.findTextSource, anchorLocation: 0)
        let oracle = try NSRegularExpression(pattern: "(?s)START.*END").numberOfMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
        print("file-backed: \(view.isFileBacked)")
        print("foundation matches: \(oracle)")
        print("editor-source matches: \(result.matchCount), error: \(String(describing: result.errorMessage))")
    }
}
