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
