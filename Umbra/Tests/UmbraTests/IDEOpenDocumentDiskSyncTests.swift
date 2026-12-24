import Foundation
@testable import Umbra
import XCTest

/// The order of events between an open buffer and its file: bursts, closing half way, a file that goes away
/// and comes back. `ExternalFileChangesTests` drives the same object through a window; here the buffer is two
/// closures, so a test can stop a reload in the middle and knows when a change has been judged.
@MainActor
final class IDEOpenDocumentDiskSyncTests: XCTestCase {
    // Made in `setUp`.
    // swiftlint:disable implicitly_unwrapped_optional
    private var directory: URL!
    private var sync: IDEOpenDocumentDiskSync!
    // swiftlint:enable implicitly_unwrapped_optional
    private var policy = IDEExternalChangePolicy.always
    private var dirty = false
    /// The sync asks whether the buffer is dirty once per judged change, right before it acts.
    private var judged = 0
    /// What each reload read, in order.
    private var reloads: [String] = []
    private var notices: [String] = []
    private var reloadGate: Gate?

    override func setUp() async throws {
        try await MainActor.run {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("disk-sync-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            sync = IDEOpenDocumentDiskSync()
            sync.policy = { [unowned self] in policy }
            sync.isDirty = { [unowned self] _ in
                judged += 1
                return dirty
            }
            sync.reload = { [unowned self] path in
                reloads.append((try? String(contentsOfFile: path, encoding: .utf8)) ?? "unreadable")
                await reloadGate?.wait()
                sync.noteReloaded(path: path)
            }
            sync.notify = { [unowned self] path, deleted in
                notices.append("\((path as NSString).lastPathComponent) \(deleted ? "deleted" : "changed")")
            }
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            sync = nil
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: Helpers

    private func write(_ text: String, to name: String = "a.txt") throws -> String {
        let url = directory.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    private func open(_ text: String) async throws -> String {
        let path = try write(text)
        sync.setOpenFiles([path])
        await baselineRead(path)
        return path
    }

    private func baselineRead(_ path: String) async {
        await waitForCondition("the baseline of \(path)") { sync.recoveryBaseline(for: path).known }
    }

    /// Reports a change and waits until it has been judged. What the judgement does, short of a reload, is done
    /// by then: it happens in the same turn.
    private func change(_ path: String) async {
        let before = judged
        sync.handle(paths: [path])
        await waitForCondition("the change to be judged") { judged > before }
    }

    // MARK: Reloads

    /// A tool that writes a file in several steps while the first reload still runs: one reload at a time, and
    /// the events in between cost one more pass together, not one each.
    func testABurstDuringAReloadCostsOneMorePass() async throws {
        let path = try await open("one\n")
        let gate = Gate()
        reloadGate = gate
        _ = try write("two\n")
        sync.handle(paths: [path])
        await waitForCondition("the first reload") { reloads.count == 1 }

        for _ in 0..<20 { sync.handle(paths: [path]) }
        XCTAssertEqual(reloads, ["two\n"])
        XCTAssertEqual(judged, 1)
        gate.open()
        await waitForCondition("the pass after the burst") { judged == 2 }
        await change(path)
        XCTAssertEqual(judged, 3)
        XCTAssertEqual(reloads, ["two\n"], "the text did not change again")
        XCTAssertEqual(sync.state(for: path), .none)
    }

    func testAnEventForTheSameBytesDoesNotReload() async throws {
        let path = try await open("one\n")
        _ = try write("one\n")
        await change(path)
        XCTAssertEqual(reloads, [])
        XCTAssertEqual(sync.state(for: path), .none)
    }

    /// Only the open files of the window are read, whatever the watcher reports.
    func testAnEventForAnotherFileIsNotJudged() async throws {
        let path = try await open("one\n")
        let other = try write("other\n", to: "b.txt")
        _ = try write("two\n")
        sync.handle(paths: [other])
        await change(path)
        XCTAssertEqual(judged, 1)
        XCTAssertEqual(sync.openPaths, [path])
    }

    // MARK: Closing

    /// The tab closed while its change was being read: nothing is reloaded, shown or announced for it.
    func testClosingTheTabDropsAChangeThatIsBeingJudged() async throws {
        let path = try await open("one\n")
        let kept = try write("kept\n", to: "b.txt")
        sync.setOpenFiles([path, kept])
        await baselineRead(kept)
        dirty = true
        _ = try write("two\n")
        sync.handle(paths: [path])
        await Task.yield()  // The judging has started and is reading the file.
        sync.setOpenFiles([kept])
        // Judged after it, and from the same queue of work.
        _ = try write("kept, changed\n", to: "b.txt")
        await change(kept)

        XCTAssertEqual(sync.states, [kept: .changedOnDisk])
        XCTAssertEqual(reloads, [])
        XCTAssertEqual(notices, [])
    }

    func testClosingTheTabDropsADeletionThatIsBeingJudged() async throws {
        let path = try await open("one\n")
        let kept = try write("kept\n", to: "b.txt")
        sync.setOpenFiles([path, kept])
        await baselineRead(kept)
        dirty = true
        try FileManager.default.removeItem(atPath: path)
        sync.handle(paths: [path])
        await Task.yield()
        sync.setOpenFiles([kept])
        _ = try write("kept, changed\n", to: "b.txt")
        await change(kept)

        XCTAssertEqual(sync.states, [kept: .changedOnDisk])
        XCTAssertEqual(notices, [])
    }

    func testClosingTheTabForgetsItsBannerAndReopeningStartsClean() async throws {
        let path = try await open("one\n")
        dirty = true
        _ = try write("two\n")
        await change(path)
        XCTAssertEqual(sync.state(for: path), .changedOnDisk)

        sync.setOpenFiles([])
        XCTAssertEqual(sync.states, [:])
        XCTAssertFalse(sync.recoveryBaseline(for: path).known)

        sync.setOpenFiles([path])
        await baselineRead(path)
        await change(path)
        XCTAssertEqual(sync.state(for: path), .none, "the reopened tab was loaded from the new text")
    }

    // MARK: Banners

    func testPuttingTheOldBytesBackClearsTheBanner() async throws {
        policy = .prompt
        let path = try await open("one\n")
        _ = try write("two\n")
        await change(path)
        XCTAssertEqual(sync.state(for: path), .changedOnDisk)

        _ = try write("one\n")
        await change(path)
        XCTAssertEqual(sync.state(for: path), .none)
        XCTAssertEqual(reloads, [])
    }

    func testKeepMineHoldsForThoseBytesOnly() async throws {
        dirty = true
        let path = try await open("one\n")
        _ = try write("two\n")
        await change(path)
        sync.keepMine(path: path)
        await change(path)
        XCTAssertEqual(sync.state(for: path), .none, "the same bytes were already answered")
        var changed = await sync.diskChangedSinceLoad(path: path)
        XCTAssertFalse(changed)
        changed = await sync.diskChangedSinceLoad(path: path, honoringKeepMine: false)
        XCTAssertTrue(changed, "Reload All from Disk still sees them")

        _ = try write("three\n")
        await change(path)
        XCTAssertEqual(sync.state(for: path), .changedOnDisk)
    }

    /// Git checks out another branch and back: the file goes away and returns.
    func testAFileThatGoesAwayAndComesBackUnchangedClearsItsBanner() async throws {
        let path = try await open("one\n")
        try FileManager.default.removeItem(atPath: path)
        await change(path)
        XCTAssertEqual(sync.state(for: path), .deletedOnDisk)
        let changed = await sync.diskChangedSinceLoad(path: path)
        XCTAssertFalse(changed, "saving a missing file recreates it, there is nothing to ask")

        _ = try write("one\n")
        await change(path)
        XCTAssertEqual(sync.state(for: path), .none)
        XCTAssertEqual(reloads, [])
    }

    func testAFileThatComesBackWithOtherTextIsReloaded() async throws {
        let path = try await open("one\n")
        try FileManager.default.removeItem(atPath: path)
        await change(path)
        _ = try write("two\n")
        await change(path)
        await waitForCondition("the reload") { reloads == ["two\n"] }
        await baselineRead(path)
        XCTAssertEqual(sync.state(for: path), .none)
    }

    /// Never Reload says it once, not once per event.
    func testNeverAnnouncesADeletionAndAChangeOnceEach() async throws {
        policy = .never
        let path = try await open("one\n")
        _ = try write("two\n")
        await change(path)
        await change(path)
        XCTAssertEqual(notices, ["a.txt changed"])

        try FileManager.default.removeItem(atPath: path)
        await change(path)
        await change(path)
        XCTAssertEqual(notices, ["a.txt changed", "a.txt deleted"])
        XCTAssertEqual(sync.states, [:])
        XCTAssertEqual(reloads, [])
    }

    // MARK: Recovery

    /// Edits recovered after a crash are judged against the file they were made from, not today's.
    func testARecoveredBufferIsJudgedAgainstTheFileItWasMadeFrom() async throws {
        dirty = true
        let path = try write("one\n")
        let then = try XCTUnwrap(DiskSnapshot.captureNow(url: URL(fileURLWithPath: path)))
        _ = try write("two\n")
        sync.adoptRecoveredBaseline(path: path, snapshot: then)
        await waitForCondition("the banner") { sync.state(for: path) == .changedOnDisk }

        try FileManager.default.removeItem(atPath: path)
        sync.adoptRecoveredBaseline(path: path, snapshot: then)
        await waitForCondition("the deleted banner") { sync.state(for: path) == .deletedOnDisk }
        XCTAssertEqual(reloads, [])
    }
}

/// Holds a reload where the test wants it.
@MainActor
private final class Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen {
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}
