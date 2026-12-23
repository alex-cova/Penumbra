import AppKit
import Foundation
import Penumbra
import XCTest
@testable import Umbra

/// The journal on its own, with a disposable folder and real text views as its buffers: it removes
/// only entries it owns, a discard wins over a pass already writing, and a failed copy is retried
/// while idle on a widening interval. Audit CE-23: `docs/audit/core-editor/evidence/recovery-*`.
@MainActor
final class IDERecoveryJournalTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private var views: [TextView] = []

    override func setUp() async throws {
        await MainActor.run {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("IDERecoveryJournalTests-\(UUID().uuidString)", isDirectory: true)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            views = []
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func manifest(_ id: UUID) -> IDERecoveryManifest {
        IDERecoveryManifest(
            documentID: id, url: nil, displayName: "Untitled", encodingID: "utf8", languageIdentifier: nil,
            selectedRanges: [IDERecoveryRange(NSRange(location: 0, length: 0))], diskBaseline: nil,
            hasDiskBaseline: false, savedAt: Date(), bodyFile: "", byteCount: 0, utf16Length: 0, sha256: ""
        )
    }

    /// An unsaved buffer as the workspace would hand it over.
    private func candidate(_ id: UUID, _ text: String, generation: UInt64 = 1) -> IDERecoveryJournal.Candidate {
        let view = TextView()
        view.text = text
        views.append(view)
        let fingerprint = IDERecoveryJournal.Candidate.Fingerprint(
            buffer: nil, generation: generation, url: nil, encodingID: "utf8", selection: [0, 0])
        return .init(manifest: manifest(id), export: view.exportDocumentText(), fingerprint: fingerprint,
                     utf16Length: (text as NSString).length)
    }

    private func journal(_ store: IDERecoveryStore, _ candidates: @escaping @MainActor () -> [IDERecoveryJournal.Candidate]) -> IDERecoveryJournal {
        let journal = IDERecoveryJournal()
        journal.store = { store }
        journal.collect = candidates
        return journal
    }

    private func eventually(_ message: String, seconds: Double = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message)
    }

    // MARK: Ownership (evidence/recovery-invalid-journal-fixture.swift)

    /// A copy the window never applied (here a damaged one, and a readable one) is not removed by a
    /// pass that has no buffer for it. The fixture's pass deleted the damaged manifest and its body.
    func testAPassDoesNotRemoveEntriesItNeitherWroteNorWasHanded() async throws {
        let store = IDERecoveryStore(directory: directory)
        let damaged = UUID(), unapplied = UUID()
        let entry = try store.write(manifest(damaged), text: "original")
        let body = directory.appendingPathComponent(entry.bodyFile)
        try Data("tampered".utf8).write(to: body)
        try store.write(manifest(unapplied), text: "never shown")
        XCTAssertEqual(store.load().invalid, ["\(damaged.uuidString).json"])

        let journal = journal(store) { [] }
        journal.resume()
        let ok = await journal.flush()
        XCTAssertTrue(ok)
        XCTAssertEqual(store.documentIDs(), [damaged, unapplied])
        XCTAssertEqual(try String(contentsOf: body, encoding: .utf8), "tampered")
        XCTAssertEqual(store.load().documents.map(\.text), ["never shown"])
    }

    /// What the journal wrote, or was handed by the restore, still goes once its buffer is clean.
    func testOwnedEntriesAreRemovedWhenTheirBufferIsNoLongerUnsaved() async throws {
        let store = IDERecoveryStore(directory: directory)
        let mine = UUID(), restored = UUID()
        try store.write(manifest(restored), text: "from the last run")
        @MainActor final class DirtyBox {
            var candidates: [IDERecoveryJournal.Candidate]
            init(_ candidates: [IDERecoveryJournal.Candidate]) { self.candidates = candidates }
        }
        let dirty = DirtyBox([candidate(mine, "typed")])
        let journal = journal(store) { dirty.candidates }
        journal.adopt([restored])
        journal.resume()
        await journal.flush()
        XCTAssertEqual(store.documentIDs(), [mine], "the handed entry had no buffer any more")
        dirty.candidates = []
        await journal.flush()
        XCTAssertEqual(store.documentIDs(), [])
    }

    // MARK: Discard race (evidence/recovery-discard-race-fixture.swift)

    /// A pass is writing when the window close or quit is confirmed. The discard waits for that one
    /// write and removes it; the pass writes nothing after. Before, the pass recreated the folder
    /// with the discarded text, which the next launch would have offered again.
    func testADiscardWinsOverAPassThatIsAlreadyWriting() async throws {
        let first = UUID(), second = UUID()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let pauseOnce = PauseOnce()
        var store = IDERecoveryStore(directory: directory)
        store.io.writeAtomically = { data, url in
            if url.pathExtension == "body", pauseOnce.take() {
                started.signal()
                _ = release.wait(timeout: .now() + 5)
            }
            try data.write(to: url, options: .atomic)
        }
        let journal = journal(store) { [self.candidate(first, "discarded one"), self.candidate(second, "discarded two")] }
        journal.resume()
        let pass = Task { await journal.flush() }
        let began = await Task.detached { waitUpTo5s(started) }.value
        XCTAssertTrue(began, "the pass never reached its write")

        // Let the write finish a little after the discard starts waiting for it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { release.signal() }
        journal.discardAllNow()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "the discard removed what was being written")

        let succeeded = await pass.value
        XCTAssertFalse(succeeded, "a discarded pass does not report success")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "the pass recreated the discarded folder")
        XCTAssertEqual(IDERecoveryStore(directory: directory).load().documents, [])
    }

    /// The async discard (Don't Save) has the same guarantee.
    func testTheAsyncDiscardAlsoLeavesNothingBehind() async throws {
        let id = UUID()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let pauseOnce = PauseOnce()
        var store = IDERecoveryStore(directory: directory)
        store.io.writeAtomically = { data, url in
            if url.pathExtension == "body", pauseOnce.take() {
                started.signal()
                _ = release.wait(timeout: .now() + 5)
            }
            try data.write(to: url, options: .atomic)
        }
        let journal = journal(store) { [self.candidate(id, "discarded")] }
        journal.resume()
        let pass = Task { await journal.flush() }
        let began = await Task.detached { waitUpTo5s(started) }.value
        XCTAssertTrue(began)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { release.signal() }
        await journal.discardAll()
        _ = await pass.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    /// Discarding the window's edits does not discard a copy the window never applied.
    func testADiscardKeepsEntriesTheWindowNeverApplied() async throws {
        let store = IDERecoveryStore(directory: directory)
        let unapplied = UUID(), mine = UUID()
        try store.write(manifest(unapplied), text: "never shown")
        let journal = journal(store) { [self.candidate(mine, "typed")] }
        journal.resume()
        await journal.flush()
        journal.discardAllNow()
        XCTAssertEqual(store.documentIDs(), [unapplied])
    }

    // MARK: Retry (evidence/recovery-idle-retry-fixture.swift)

    /// A failed copy is retried while idle, with no further edit, on a widening interval; the error
    /// is posted once and the recovery once.
    func testAFailedCopyIsRetriedWhileIdleOnAWideningInterval() async throws {
        let id = UUID()
        let attempts = Counter()
        let failing = Flag(true)
        var store = IDERecoveryStore(directory: directory)
        store.io.writeAtomically = { data, url in
            if url.pathExtension == "body" {
                attempts.increment()
                if failing.value { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
            }
            try data.write(to: url, options: .atomic)
        }
        let journal = journal(store) { [self.candidate(id, "unsaved")] }
        journal.idleDelay = .milliseconds(20)
        journal.maximumRetryPeriods = 8
        var posts: [IDENotificationSeverity] = []
        journal.post = { _, _, severity in posts.append(severity) }
        journal.resume()

        // Failing throughout: retries at 2, 4, 8, 8 … idle periods after each attempt.
        try await Task.sleep(for: .milliseconds(1_200))
        let whileFailing = attempts.value
        XCTAssertGreaterThanOrEqual(whileFailing, 3, "no retry happened while idle")
        // 1,200 ms is 60 periods of 20 ms: 1 + (2 + 4 + 8 + 8 …) fits at most 9 attempts, plus timer slack.
        XCTAssertLessThanOrEqual(whileFailing, 12, "retries are not bounded")
        XCTAssertEqual(posts, [.error], "one error notification for the whole run of failures")
        XCTAssertEqual(journal.retryPeriods, 8)

        failing.value = false
        await eventually("the copy was not retried once writing worked again", seconds: 3) {
            IDERecoveryStore(directory: directory).load().documents.count == 1
        }
        XCTAssertEqual(IDERecoveryStore(directory: directory).load().documents.map(\.text), ["unsaved"])
        await eventually("no success notice") { posts == [.error, .success] }
        XCTAssertNil(journal.currentFailure)
        XCTAssertEqual(journal.retryPeriods, 0)

        // Written: the idle task stops and nothing more is attempted.
        let afterSuccess = attempts.value
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(attempts.value, afterSuccess, "the journal kept writing after it succeeded")
    }

    /// An edit while failing is still tried after the usual idle period, not after the backoff.
    func testAnEditWhileFailingIsTriedWithoutWaitingForTheBackoff() async throws {
        let id = UUID()
        let attempts = Counter()
        let failing = Flag(true)
        var store = IDERecoveryStore(directory: directory)
        store.io.writeAtomically = { data, url in
            if url.pathExtension == "body" {
                attempts.increment()
                if failing.value { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) }
            }
            try data.write(to: url, options: .atomic)
        }
        @MainActor final class GenerationBox {
            var value: UInt64 = 1
        }
        let generation = GenerationBox()
        let journal = journal(store) { [self.candidate(id, "v\(generation.value)", generation: generation.value)] }
        journal.idleDelay = .milliseconds(20)
        journal.maximumRetryPeriods = 1_000
        journal.resume()
        await eventually("first attempt") { attempts.value >= 3 }
        // The backoff is now long; writing works again and the user types.
        try await Task.sleep(for: .milliseconds(100))
        failing.value = false
        generation.value = 2
        journal.noteEdit()
        await eventually("the edit waited for the backoff", seconds: 1) {
            IDERecoveryStore(directory: directory).load().documents.map(\.text) == ["v2"]
        }
    }
}

/// Blocks a detached task (never the main actor) until `semaphore` is signalled.
private func waitUpTo5s(_ semaphore: DispatchSemaphore) -> Bool {
    semaphore.wait(timeout: .now() + 5) == .success
}

private final class PauseOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
