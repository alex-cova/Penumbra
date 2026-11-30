import AppKit
import Penumbra
import XCTest

/// Line endings, encodings, trailing newline, symlinks and failing saves.
@MainActor
final class FileIOProbes: XCTestCase {
    private func open(_ url: URL) async throws -> (WorkbenchDocument, NSWindow, TextView) {
        let document = try await WorkbenchDocument.load(contentsOf: url)
        let (window, textView) = makeWindowedTextView()
        guard let state = document.pendingState else {
            XCTFail("no pending state for \(url.lastPathComponent)")
            throw CocoaError(.fileReadUnknown)
        }
        textView.setState(state)
        textView.layoutIfNeeded()
        _ = textView.focusTextInput()
        return (document, window, textView)
    }

    private func bareLineFeeds(in data: Data) -> Int {
        let bytes = [UInt8](data)
        var count = 0
        for index in bytes.indices where bytes[index] == 0x0A && (index == 0 || bytes[index - 1] != 0x0D) {
            count += 1
        }
        return count
    }

    // MARK: Line endings

    func testCRLFFileKeepsCRLFWhenEnterIsTyped() async throws {
        let url = try Fixtures.scratchCopy(of: "encodings/crlf.txt")
        let (document, window, textView) = try await open(url)
        defer { window.close() }
        probe("crlf.detected", "state.detectedLineEndings=\(String(describing: document.pendingState?.detectedLineEndings)) textView.lineEndings=\(textView.lineEndings)")

        let firstBreak = (textView.text as NSString).range(of: "\r\n").location
        textView.selectedRange = NSRange(location: firstBreak, length: 0)
        send(Keys.returnKey, "\r", to: textView)
        pump()
        _ = try await document.save(from: textView)
        let saved = try Data(contentsOf: url)
        let bare = bareLineFeeds(in: saved)
        probe("crlf.enter", "bare LF bytes after Enter + save = \(bare); saved=\(saved.map { String(format: "%02x", $0) }.joined().prefix(80))")
        XCTAssertEqual(textView.lineEndings, .crlf, "a CRLF file should open with CRLF as the inserted line ending")
        XCTAssertEqual(bare, 0, "Enter in a CRLF file wrote a bare LF: the file now has mixed line endings")
    }

    func testCRFileKeepsCRWhenEnterIsTyped() async throws {
        let url = try Fixtures.scratchCopy(of: "encodings/cr.txt")
        let (document, window, textView) = try await open(url)
        defer { window.close() }
        probe("cr.detected", "state.detectedLineEndings=\(String(describing: document.pendingState?.detectedLineEndings)) textView.lineEndings=\(textView.lineEndings)")
        textView.selectedRange = NSRange(location: 4, length: 0)
        send(Keys.returnKey, "\r", to: textView)
        pump()
        _ = try await document.save(from: textView)
        let saved = try Data(contentsOf: url)
        probe("cr.enter", "LF bytes after Enter + save = \(saved.filter { $0 == 0x0A }.count)")
        XCTAssertEqual(saved.filter { $0 == 0x0A }.count, 0, "Enter in a CR file wrote an LF")
    }

    func testPasteIntoCRLFFile() async throws {
        let url = try Fixtures.scratchCopy(of: "encodings/crlf.txt")
        let (document, window, textView) = try await open(url)
        defer { window.close() }
        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.insertText("pasted one\npasted two\n")
        pump()
        _ = try await document.save(from: textView)
        let bare = bareLineFeeds(in: try Data(contentsOf: url))
        probe("crlf.paste", "bare LF bytes after inserting LF text + save = \(bare)")
        XCTAssertEqual(bare, 0, "inserted LF text was not normalised to the file's CRLF")
    }

    // MARK: Encodings, BOM, trailing newline

    func testRoundTripUnchangedAndEdited() async throws {
        let cases: [(String, String.Encoding, Data)] = [
            ("encodings/lf.txt", .utf8, Data()),
            ("encodings/crlf.txt", .utf8, Data()),
            ("encodings/cr.txt", .utf8, Data()),
            ("encodings/utf8_bom.txt", .utf8, Data([0xEF, 0xBB, 0xBF])),
            ("encodings/utf16le_bom.txt", .utf16LittleEndian, Data([0xFF, 0xFE])),
            ("encodings/utf16be_bom.txt", .utf16BigEndian, Data([0xFE, 0xFF])),
            ("encodings/latin1.txt", .isoLatin1, Data()),
            ("encodings/no_trailing_newline.txt", .utf8, Data()),
        ]
        var failures: [String] = []
        for (name, encoding, bom) in cases {
            let url = try Fixtures.scratchCopy(of: name)
            let original = try Data(contentsOf: url)
            let (document, window, textView) = try await open(url)
            defer { window.close() }
            let detected = document.encoding
            _ = try await document.save(from: textView)
            let unchanged = try Data(contentsOf: url)
            let unchangedOK = unchanged == original

            textView.replace(NSRange(location: 0, length: 0), withText: "Ä")
            pump()
            _ = try await document.save(from: textView)
            let edited = try Data(contentsOf: url)
            let body = edited.starts(with: bom) ? edited.dropFirst(bom.count) : edited
            let decoded = String(data: Data(body), encoding: encoding)
            let originalBody = original.starts(with: bom) ? original.dropFirst(bom.count) : original
            let expected = String(data: Data(originalBody), encoding: encoding).map { "Ä" + $0 }
            let editedOK = edited.starts(with: bom) && decoded != nil && decoded == expected
            probe("roundtrip.\(name)", "detected=\(detected) unchangedByteIdentical=\(unchangedOK) editedPreservesEncodingBOMAndEnding=\(editedOK)")
            if !unchangedOK || !editedOK { failures.append(name) }
        }
        XCTAssertEqual(failures, [], "files that did not round-trip")
    }

    func testBinaryFileOpen() async throws {
        let url = try Fixtures.scratchCopy(of: "encodings/binary.bin")
        do {
            let document = try await WorkbenchDocument.load(contentsOf: url)
            probe("binary.open", "loaded as text, encoding=\(document.encoding)")
        } catch {
            probe("binary.open", "refused: \(error)")
        }
    }

    // MARK: Save edge cases

    func testSaveThroughSymlinkKeepsTheLink() async throws {
        let target = try Fixtures.scratchCopy(of: "encodings/lf.txt")
        let link = target.deletingLastPathComponent().appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let (document, window, textView) = try await open(link)
        defer { window.close() }
        textView.replace(NSRange(location: 0, length: 0), withText: "EDIT ")
        _ = try await document.save(from: textView)
        let attributes = try FileManager.default.attributesOfItem(atPath: link.path)
        let isLink = (attributes[.type] as? FileAttributeType) == .typeSymbolicLink
        let targetText = try String(contentsOf: target, encoding: .utf8)
        probe("symlink.save", "link still a symlink=\(isLink); target updated=\(targetText.hasPrefix("EDIT "))")
        XCTAssertTrue(isLink, "saving through a symlink replaced the link with a regular file")
        XCTAssertTrue(targetText.hasPrefix("EDIT "), "the symlink's target was not updated")
    }

    func testSaveOverReadOnlyFile() async throws {
        let url = try Fixtures.scratchCopy(of: "encodings/lf.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        let (document, window, textView) = try await open(url)
        defer { window.close() }
        textView.replace(NSRange(location: 0, length: 0), withText: "EDIT ")
        do {
            _ = try await document.save(from: textView)
            let text = try String(contentsOf: url, encoding: .utf8)
            let mode = (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1
            probe("readonly.file.save", "save SUCCEEDED over a 0444 file; content changed=\(text.hasPrefix("EDIT ")); mode now=\(String(mode, radix: 8))")
        } catch {
            probe("readonly.file.save", "save refused: \(error) — \(error.localizedDescription)")
        }
    }

    func testSaveIntoReadOnlyDirectory() async throws {
        let url = try Fixtures.scratchCopy(of: "encodings/lf.txt")
        let folder = url.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let (document, window, textView) = try await open(url)
        defer { window.close() }
        textView.replace(NSRange(location: 0, length: 0), withText: "EDIT ")
        do {
            _ = try await document.save(from: textView)
            probe("readonly.dir.save", "save succeeded (file writable, folder read-only)")
        } catch {
            let original = try String(contentsOf: url, encoding: .utf8)
            probe("readonly.dir.save", "save failed: \(error) — '\(error.localizedDescription)'; original intact=\(!original.hasPrefix("EDIT "))")
            XCTFail("a writable file in a read-only folder cannot be saved (no in-place fallback): \(error)")
        }
    }

    /// Needs AUDIT_FULL_VOLUME pointing at a nearly full volume (see audit/REPORT.md).
    func testSaveOnFullDisk() async throws {
        guard let volume = ProcessInfo.processInfo.environment["AUDIT_FULL_VOLUME"] else {
            throw XCTSkip("set AUDIT_FULL_VOLUME to a small mounted volume")
        }
        let url = URL(fileURLWithPath: volume).appendingPathComponent("full-\(UUID().uuidString).txt")
        let original = String(repeating: "original line\n", count: 2_000)
        try original.write(to: url, atomically: false, encoding: .utf8)
        let (document, window, textView) = try await open(url)
        defer { window.close() }
        textView.replace(NSRange(location: 0, length: 0), withText: String(repeating: "y", count: 8 * 1024 * 1024))
        do {
            _ = try await document.save(from: textView)
            probe("diskfull.save", "save unexpectedly succeeded")
        } catch {
            let after = try String(contentsOf: url, encoding: .utf8)
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: volume).filter { $0.contains(".tmp") }
            probe("diskfull.save", "error=\(error) message='\(error.localizedDescription)' original intact=\(after == original) temp leftovers=\(leftovers)")
            XCTAssertEqual(after, original)
            XCTAssertTrue(leftovers.isEmpty)
        }
        try? FileManager.default.removeItem(at: url)
    }
}
