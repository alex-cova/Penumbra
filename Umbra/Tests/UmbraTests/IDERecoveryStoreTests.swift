import Foundation
import XCTest
@testable import Umbra

/// The recovery folder on its own: exact text back, an interrupted or failed write leaves the
/// previous copy usable, a damaged copy is refused but kept, and leftovers are cleaned.
final class IDERecoveryStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IDERecoveryStoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory)
    }

    private func manifest(_ id: UUID, url: URL? = nil, encoding: String = "utf8") -> IDERecoveryManifest {
        IDERecoveryManifest(
            documentID: id, url: url, displayName: url?.lastPathComponent ?? "Untitled", encodingID: encoding,
            languageIdentifier: "swift", selectedRanges: [IDERecoveryRange(NSRange(location: 2, length: 3))],
            diskBaseline: nil, hasDiskBaseline: false, savedAt: Date(), bodyFile: "", byteCount: 0,
            utf16Length: 0, sha256: ""
        )
    }

    func testRoundTripKeepsTheExactTextIncludingUnicodeAndLineEndings() throws {
        let store = IDERecoveryStore(directory: directory)
        let id = UUID()
        let text = "héllo 👩🏽‍💻\r\n\tlet π = 3\n\u{FEFF}end"
        try store.write(manifest(id, url: URL(fileURLWithPath: "/tmp/a.swift"), encoding: "cp1252"), text: text)

        let loaded = store.load()
        XCTAssertEqual(loaded.invalid, [])
        XCTAssertEqual(loaded.documents.count, 1)
        let document = try XCTUnwrap(loaded.documents.first)
        XCTAssertEqual(document.text, text)
        XCTAssertEqual(document.manifest.encodingID, "cp1252")
        XCTAssertEqual(document.manifest.utf16Length, (text as NSString).length)
        XCTAssertEqual(document.manifest.selectedRanges, [IDERecoveryRange(NSRange(location: 2, length: 3))])
    }

    func testRewritingReplacesTheBodyAndLeavesOneFile() throws {
        let store = IDERecoveryStore(directory: directory)
        let id = UUID()
        try store.write(manifest(id), text: "one")
        try store.write(manifest(id), text: "two")
        XCTAssertEqual(store.load().documents.map(\.text), ["two"])
        let bodies = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".body") }
        XCTAssertEqual(bodies.count, 1)
    }

    /// Disk full (or any failure) while writing the new body: the previous copy is still what loads.
    func testAFailedBodyWriteKeepsThePreviousCopy() throws {
        let id = UUID()
        try IDERecoveryStore(directory: directory).write(manifest(id), text: "kept")
        var failing = IDERecoveryStore(directory: directory)
        failing.io.writeAtomically = { _, url in
            if url.pathExtension == "body" { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
            try Data().write(to: url)
        }
        XCTAssertThrowsError(try failing.write(manifest(id), text: "lost")) { error in
            XCTAssertTrue((error as? IDESessionWriteError)?.isDiskFull == true)
        }
        XCTAssertEqual(IDERecoveryStore(directory: directory).load().documents.map(\.text), ["kept"])
    }

    /// Interrupted after the new body was written but before the manifest moved: the old manifest
    /// still names the old body, and the stray new body is removed on the next read.
    func testAnInterruptedManifestWriteKeepsThePreviousCopyAndCleansTheStrayBody() throws {
        let id = UUID()
        try IDERecoveryStore(directory: directory).write(manifest(id), text: "kept")
        var interrupted = IDERecoveryStore(directory: directory)
        interrupted.io.writeAtomically = { data, url in
            if url.pathExtension == "json" {
                // A temporary file left half-written, as a crash during the write would.
                try data.prefix(5).write(to: url.deletingLastPathComponent().appendingPathComponent(".x.json.tmp"))
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            }
            try data.write(to: url, options: .atomic)
        }
        XCTAssertThrowsError(try interrupted.write(manifest(id), text: "new"))
        // Simulate the body surviving the crash (the store removes it on failure; a crash would not).
        try Data("new".utf8).write(to: directory.appendingPathComponent("\(id.uuidString)-stray.body"))

        let store = IDERecoveryStore(directory: directory)
        XCTAssertEqual(store.load().documents.map(\.text), ["kept"])
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(names.contains("\(id.uuidString)-stray.body"))
        XCTAssertFalse(names.contains(".x.json.tmp"))
        XCTAssertEqual(names.filter { $0.hasSuffix(".body") }.count, 1)
    }

    func testADamagedBodyIsRefusedButNotDeleted() throws {
        let store = IDERecoveryStore(directory: directory)
        let id = UUID()
        let written = try store.write(manifest(id), text: "original")
        let body = directory.appendingPathComponent(written.bodyFile)
        try Data("tampered".utf8).write(to: body)

        let loaded = store.load()
        XCTAssertEqual(loaded.documents, [])
        XCTAssertEqual(loaded.invalid, ["\(id.uuidString).json"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: body.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.manifestURL(for: id).path))
    }

    func testAnUnwritableFolderThrowsAPermissionErrorAndKeepsThePreviousCopy() throws {
        let store = IDERecoveryStore(directory: directory)
        let id = UUID()
        try store.write(manifest(id), text: "kept")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try store.write(manifest(id), text: "new")) { error in
            XCTAssertTrue((error as? IDESessionWriteError)?.isPermissionDenied == true, "\(error)")
        }
        XCTAssertEqual(store.load().documents.map(\.text), ["kept"])
    }

    func testRemoveDropsOneEntryAndRemoveAllTheFolder() throws {
        let store = IDERecoveryStore(directory: directory)
        let a = UUID(), b = UUID()
        try store.write(manifest(a), text: "a")
        try store.write(manifest(b), text: "b")
        try store.remove(documentID: a)
        XCTAssertEqual(store.documentIDs(), [b])
        XCTAssertEqual(store.load().documents.map(\.text), ["b"])
        try store.removeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    // MARK: Unreadable entries keep their text (audit CE-23, evidence/recovery-invalid-manifest-*)

    private func bodies(of id: UUID, in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix("\(id.uuidString)-") && $0.hasSuffix(".body") }
    }

    /// A malformed manifest cannot name its body, so `load()` must not treat the body as a stray.
    func testAMalformedManifestKeepsItsBody() throws {
        let store = IDERecoveryStore(directory: directory)
        let id = UUID()
        let written = try store.write(manifest(id), text: "only copy of the edits")
        try Data("{ not json".utf8).write(to: store.manifestURL(for: id))

        let loaded = store.load()
        XCTAssertEqual(loaded.documents, [])
        XCTAssertEqual(loaded.invalid, ["\(id.uuidString).json"])
        let body = directory.appendingPathComponent(written.bodyFile)
        XCTAssertEqual(try String(contentsOf: body, encoding: .utf8), "only copy of the edits", "the body was deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.manifestURL(for: id).path))
        _ = store.load()
        XCTAssertTrue(FileManager.default.fileExists(atPath: body.path), "a second read keeps it too")
    }

    /// A manifest from a newer Umbra is refused, and its body stays for that version to read.
    func testAManifestFromANewerVersionKeepsItsBody() throws {
        let store = IDERecoveryStore(directory: directory)
        let id = UUID()
        var written = try store.write(manifest(id), text: "newer format")
        written.version = IDERecoveryManifest.currentVersion + 1
        try JSONEncoder().encode(written).write(to: store.manifestURL(for: id))

        let loaded = store.load()
        XCTAssertEqual(loaded.invalid, ["\(id.uuidString).json"])
        XCTAssertEqual(try bodies(of: id, in: directory), [written.bodyFile])
    }

    /// Protecting an unreadable entry does not stop the cleanup of other documents' strays, and a
    /// manifest whose name is not a document id keeps every stray (it could be any of them).
    func testStraysOfOtherDocumentsAreStillRemovedUnlessAManifestCannotBeAttributed() throws {
        let store = IDERecoveryStore(directory: directory)
        let broken = UUID(), healthy = UUID()
        try store.write(manifest(broken), text: "b")
        try Data("garbage".utf8).write(to: store.manifestURL(for: broken))
        let kept = try store.write(manifest(healthy), text: "h")
        let stray = directory.appendingPathComponent("\(healthy.uuidString)-stray.body")
        try Data("interrupted".utf8).write(to: stray)

        XCTAssertEqual(store.load().documents.map(\.text), ["h"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path), "the healthy document's stray goes")
        XCTAssertEqual(try bodies(of: broken, in: directory).count, 1, "the broken document's body stays")
        XCTAssertEqual(try bodies(of: healthy, in: directory), [kept.bodyFile])

        try Data("interrupted".utf8).write(to: stray)
        try Data("?".utf8).write(to: directory.appendingPathComponent("renamed.json"))
        _ = store.load()
        XCTAssertTrue(FileManager.default.fileExists(atPath: stray.path), "an unattributable manifest keeps every stray")
    }

    func testQuarantineMovesAnUnreadableEntryWithItsBodiesOutOfTheWindowFolder() throws {
        let files = IDESessionFiles(directory: directory)
        let window = UUID()
        let store = IDERecoveryStore.forWindow(window, in: files)
        let broken = UUID(), healthy = UUID()
        let brokenEntry = try store.write(manifest(broken), text: "salvage me")
        try Data("{".utf8).write(to: store.manifestURL(for: broken))
        try store.write(manifest(healthy), text: "fine")

        let loaded = store.load()
        let target = try XCTUnwrap(store.quarantine(loaded.invalid))
        XCTAssertEqual(target.deletingLastPathComponent(), IDERecoveryStore.unreadableRoot(besides: store.directory))
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent(brokenEntry.bodyFile), encoding: .utf8), "salvage me")
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("\(broken.uuidString).json")), Data("{".utf8))
        XCTAssertEqual(store.documentIDs(), [healthy], "the readable entry stays in place")
        XCTAssertEqual(store.load().invalid, [])
        XCTAssertEqual(IDERecoveryStore.orphanedStores(in: files, knownWindowIDs: []).map(\.directory.lastPathComponent),
                       [window.uuidString], "the Unreadable folder is never taken for a window's")
        XCTAssertNil(store.quarantine([]))
    }

    /// Removing the entries copied elsewhere keeps an entry that was not, and the folder with it.
    func testRemovingSomeEntriesKeepsTheRestAndDropsAnEmptyFolder() throws {
        let store = IDERecoveryStore(directory: directory)
        let a = UUID(), b = UUID()
        try store.write(manifest(a), text: "a")
        try store.write(manifest(b), text: "b")
        try store.remove(documentIDs: [a])
        XCTAssertEqual(store.documentIDs(), [b])
        XCTAssertEqual(store.load().documents.map(\.text), ["b"])
        try store.remove(documentIDs: [b])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testOrphanedStoresAreTheFoldersOfWindowsWithNoSession() throws {
        let files = IDESessionFiles(directory: directory)
        let known = UUID(), orphan = UUID()
        try IDERecoveryStore.forWindow(known, in: files).write(manifest(UUID()), text: "k")
        try IDERecoveryStore.forWindow(orphan, in: files).write(manifest(UUID()), text: "o")
        let orphans = IDERecoveryStore.orphanedStores(in: files, knownWindowIDs: [known])
        XCTAssertEqual(orphans.map(\.directory.lastPathComponent), [orphan.uuidString])
    }
}

#if DEBUG
/// The full-app harness refuses to run against anything but its own disposable profile.
final class IDERecoveryHarnessIsolationTests: XCTestCase {
    private let root = "/private/tmp/harness-root"
    private var good: [String: String] {
        ["UMBRA_RECOVERY_HARNESS_ROOT": root, "HOME": root + "/home", "CFFIXED_USER_HOME": root + "/home"]
    }
    private var arguments: [String] { ["UmbraRecoveryHarness-1", "--session-dir", root + "/session"] }

    func testAFullyIsolatedProfileIsAccepted() {
        XCTAssertNil(IDERecoveryHarness.isolationProblem(environment: good, arguments: arguments, processName: "UmbraRecoveryHarness-1"))
    }

    func testEveryStoreOutsideTheRootIsRefused() {
        var realHome = good
        realHome["HOME"] = NSHomeDirectory()
        XCTAssertNotNil(IDERecoveryHarness.isolationProblem(environment: realHome, arguments: arguments, processName: "UmbraRecoveryHarness-1"))
        var noFixedHome = good
        noFixedHome["CFFIXED_USER_HOME"] = nil
        XCTAssertNotNil(IDERecoveryHarness.isolationProblem(environment: noFixedHome, arguments: arguments, processName: "UmbraRecoveryHarness-1"))
        XCTAssertNotNil(IDERecoveryHarness.isolationProblem(environment: good, arguments: ["Umbra"], processName: "UmbraRecoveryHarness-1"),
                        "no --session-dir")
        XCTAssertNotNil(IDERecoveryHarness.isolationProblem(environment: good, arguments: ["x", "--session-dir", "/tmp/elsewhere"], processName: "UmbraRecoveryHarness-1"))
        XCTAssertNotNil(IDERecoveryHarness.isolationProblem(environment: good, arguments: arguments, processName: "Umbra"),
                        "the real UserDefaults domain")
        XCTAssertNotNil(IDERecoveryHarness.isolationProblem(environment: good, arguments: arguments + ["--acp-ui-test"], processName: "UmbraRecoveryHarness-1"))
        var sibling = good
        sibling["HOME"] = root + "-other/home"
        sibling["CFFIXED_USER_HOME"] = root + "-other/home"
        XCTAssertNotNil(IDERecoveryHarness.isolationProblem(environment: sibling, arguments: arguments, processName: "UmbraRecoveryHarness-1"),
                        "a sibling folder sharing the prefix is outside")
    }
}
#endif

#if DEBUG
extension IDERecoveryHarnessIsolationTests {
    /// `/tmp` is `/private/tmp`: a root written one way and a session folder the other are the same place.
    func testTmpAndPrivateTmpSpellingsAreTheSameRoot() {
        let env = ["UMBRA_RECOVERY_HARNESS_ROOT": "/tmp/harness-x", "HOME": "/private/tmp/harness-x/home", "CFFIXED_USER_HOME": "/tmp/harness-x/home"]
        XCTAssertNil(IDERecoveryHarness.isolationProblem(
            environment: env, arguments: ["x", "--session-dir", "/private/tmp/harness-x/session"], processName: "UmbraRecoveryHarness-2"))
        XCTAssertNotNil(IDERecoveryHarness.isolationProblem(
            environment: env, arguments: ["x", "--session-dir", "/private/tmp/harness-y/session"], processName: "UmbraRecoveryHarness-2"))
    }
}
#endif
