import EditorIntelligence
import XCTest
@testable import Umbra

/// Replace in Files plans off the main actor, and a superseded plan stops reading files.
final class IDEWorkspaceFindInFilesPlanTests: XCTestCase {
    func testACancelledPlanReadsNoMoreFiles() async {
        let urls = (0..<3).map { URL(fileURLWithPath: "/nowhere/\($0).txt") }
        let live = Dictionary(uniqueKeysWithValues: urls.map { ($0, "needle\n") })
        let query = WorkspaceSearchQuery(text: "needle")

        let planned = IDEWorkspace.plannedReplacements(for: query, replacement: "pin", in: urls, live: live)
        XCTAssertEqual(planned.entries.count, 3)

        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return IDEWorkspace.plannedReplacements(for: query, replacement: "pin", in: urls, live: live)
        }
        task.cancel()
        let cancelled = await task.value
        XCTAssertEqual(cancelled.entries.count, 0)
        XCTAssertEqual(cancelled.unreadable, 0)
    }
}
