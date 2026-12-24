import AppKit
import GitIntelligence
import SwiftUI
import XCTest
@testable import Umbra

/// How many change-row bodies run while the commit field changes. Debug, not Instruments.
/// A 2,000-file repository, an offscreen hosting view, twenty assignments to `commitMessage`
/// (the same observation the text field's binding writes).
@MainActor
final class IDEGitChangesListMeasurementTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var workspace: IDEWorkspace?
    private var window: NSWindow?
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        let (directory, runner) = try await MainActor.run {
            try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath), "git is not installed at \(SystemGitRunner.executablePath)")
            IDEWorkspace.isSessionPersistenceEnabled = false
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("git-list-measure-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return (directory!, runner)
        }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            window?.contentView = nil
            window?.close()
            window = nil
            workspace?.teardown()
            workspace = nil
            IDEWorkspace.isSessionPersistenceEnabled = true
            if let directory { try? FileManager.default.removeItem(at: directory) }
        }
    }

    func testTypingTheCommitMessageDoesNotRebuildChangeRows() async throws {
        let count = 2_000
        let bytes = Data("a\n".utf8)
        for index in 0..<count {
            try bytes.write(to: directory.appendingPathComponent(String(format: "f%04d.txt", index)))
        }
        _ = try await runner.run(["add", "-A"], in: directory)
        _ = try await runner.run(["commit", "-q", "-m", "base"], in: directory)
        let edited = Data("b\n".utf8)
        for index in 0..<count {
            try edited.write(to: directory.appendingPathComponent(String(format: "f%04d.txt", index)))
        }

        let workspace = try await showPanel(changes: count)

        let beforeRows = IDEBodyDiagnostics.count("IDESourceControlChangeRow")
        XCTAssertGreaterThan(beforeRows, 0, "the list did not realize any rows")
        let beforePanel = IDEBodyDiagnostics.count("IDEChangesPanel")
        let beforeDiff = IDEBodyDiagnostics.count("IDEEmbeddedDiffView")
        let beforeComposer = IDEBodyDiagnostics.count("IDEGitCommitComposer")
        let clock = ContinuousClock()
        let started = clock.now
        for _ in 0..<20 {
            workspace.gitStatus.commitMessage.append("a")
            await spin()
        }
        let elapsed = clock.now - started
        let rowDelta = IDEBodyDiagnostics.count("IDESourceControlChangeRow") - beforeRows
        let panelDelta = IDEBodyDiagnostics.count("IDEChangesPanel") - beforePanel
        let diffDelta = IDEBodyDiagnostics.count("IDEEmbeddedDiffView") - beforeDiff
        let composerDelta = IDEBodyDiagnostics.count("IDEGitCommitComposer") - beforeComposer
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        print(
            "CHANGES_LIST rows=\(rowDelta) panel=\(panelDelta) composer=\(composerDelta) diff=\(diffDelta) characters=20 changes=\(count) " +
            "elapsed=\(elapsed) configuration=\(configuration) NSHostingView 360x640 offscreen no file selected"
        )
        XCTAssertEqual(workspace.gitStatus.changes.count, count)
        XCTAssertEqual(workspace.gitStatus.commitMessage.count, 20)
        XCTAssertEqual(rowDelta, 0, "commit-field edits rebuilt change rows")
        XCTAssertEqual(diffDelta, 0)
        // Only the composer reads the message, so typing re-evaluates it and nothing around it.
        XCTAssertGreaterThan(composerDelta, 0, "the composer did not update while the message changed")
        XCTAssertEqual(panelDelta, 0, "typing re-evaluated the whole Changes panel")
    }

    /// A saved file starts a status refresh, which moves the refresh state twice. When it finds the same
    /// changes, the rows have nothing new to paint.
    func testARefreshThatFindsTheSameChangesDoesNotRebuildChangeRows() async throws {
        let files = (0..<10).map { directory.appendingPathComponent("f\($0).txt") }
        for file in files { try Data("a\n".utf8).write(to: file) }
        _ = try await runner.run(["add", "-A"], in: directory)
        _ = try await runner.run(["commit", "-q", "-m", "base"], in: directory)
        for file in files { try Data("b\n".utf8).write(to: file) }
        let workspace = try await showPanel(changes: files.count)

        let before = IDEBodyDiagnostics.count("IDESourceControlChangeRow")
        XCTAssertGreaterThan(before, 0, "the list did not realize any rows")
        for _ in 0..<3 {
            let epoch = workspace.gitStatus.lastAppliedRefreshEpoch
            workspace.gitStatus.refresh()
            try await waitUntil("the refresh") { workspace.gitStatus.lastAppliedRefreshEpoch > epoch }
            await spin()
            await spin()
        }
        XCTAssertEqual(
            IDEBodyDiagnostics.count("IDESourceControlChangeRow"), before, "a refresh with nothing new rebuilt the rows")

        // The list still follows a real change.
        try Data("a\n".utf8).write(to: files[0])
        workspace.gitStatus.refresh()
        try await waitUntil("the reverted file to leave") { workspace.gitStatus.changes.count == files.count - 1 }
        await spin()
        await spin()
        XCTAssertGreaterThan(IDEBodyDiagnostics.count("IDESourceControlChangeRow"), before)
    }

    /// The Changes panel on `directory`, in an offscreen window, once its status lists `count` files.
    private func showPanel(changes count: Int) async throws -> IDEWorkspace {
        let workspace = IDEWorkspace()
        self.workspace = workspace
        workspace.bootstrap()
        workspace.gitStatus.setRoot(directory)
        try await waitUntil("\(count) changes") { workspace.gitStatus.changes.count == count }

        let host = NSHostingView(
            rootView: IDEChangesPanel(gitStatus: workspace.gitStatus)
                .environment(workspace)
                .frame(width: 360, height: 640)
        )
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 360, height: 640),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        self.window = window
        host.layoutSubtreeIfNeeded()
        await spin()
        await spin()
        return workspace
    }

    private func spin() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = 30, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(description)") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
