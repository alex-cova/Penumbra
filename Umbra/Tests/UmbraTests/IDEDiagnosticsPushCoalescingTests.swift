import Foundation
import XCTest
@testable import Umbra

/// Regression tests for SP-07: language-server diagnostic pushes only refresh panes displaying the
/// pushed URI (matching across symlinked paths) and coalesce bursts into a bounded number of refreshes.
@MainActor
final class IDEDiagnosticsPushCoalescingTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!

    override func setUp() async throws {
        try await MainActor.run {
            IDEWorkspace.isSessionPersistenceEnabled = false
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("umbra-diag-coalesce-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testPushingFiveHundredFilesCoalescesAndOnlyRefreshesMatchingPanes() async throws {
        let openA = directory.appendingPathComponent("OpenA.swift")
        let openB = directory.appendingPathComponent("OpenB.swift")
        try "let a = 1\n".write(to: openA, atomically: true, encoding: .utf8)
        try "let b = 2\n".write(to: openB, atomically: true, encoding: .utf8)

        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.bootstrap()
        workspace.diagnostics.refreshCoalesceInterval = .milliseconds(30)

        await workspace.openDocument(from: openA)
        let paneA = workspace.workbench.activePaneID
        await workspace.openDocument(from: openB, inRightSplit: true)
        let paneB = workspace.workbench.activePaneID
        XCTAssertNotEqual(paneA, paneB)

        // Ensure hosts are realized and carry document URLs.
        _ = workspace.host(for: paneA)
        _ = workspace.host(for: paneB)

        var refreshed: [UUID] = []
        workspace.diagnostics.onPaneRefreshed = { paneID in
            refreshed.append(paneID)
        }

        // Push 499 unrelated files plus a symlinked spelling of OpenA, and repeat OpenA several times.
        let canonicalOpenA = openA.resolvingSymlinksInPath()
        for i in 0..<499 {
            let unrelated = directory.appendingPathComponent("Other\(i).swift")
            workspace.diagnostics.refreshEditors(matching: unrelated.absoluteString)
        }
        workspace.diagnostics.refreshEditors(matching: openA.absoluteString)
        workspace.diagnostics.refreshEditors(matching: canonicalOpenA.absoluteString)
        workspace.diagnostics.refreshEditors(matching: canonicalOpenA.absoluteString)

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while refreshed.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Let any stray duplicate timers fire if coalescing were broken.
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(refreshed, [paneA], "expected one coalesced refresh on paneA and none on paneB")
    }

    func testPushingOnlyUnopenedFilesTriggersNoRefreshes() async throws {
        let openA = directory.appendingPathComponent("OpenA.swift")
        try "let a = 1\n".write(to: openA, atomically: true, encoding: .utf8)

        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        workspace.bootstrap()
        workspace.diagnostics.refreshCoalesceInterval = .milliseconds(20)

        await workspace.openDocument(from: openA)
        _ = workspace.host(for: workspace.workbench.activePaneID)

        var refreshed: [UUID] = []
        workspace.diagnostics.onPaneRefreshed = { paneID in
            refreshed.append(paneID)
        }

        for i in 0..<50 {
            let unrelated = directory.appendingPathComponent("Closed\(i).swift")
            workspace.diagnostics.refreshEditors(matching: unrelated.absoluteString)
        }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(refreshed.isEmpty, "pushes for non-open files must not refresh open panes")
    }
}
