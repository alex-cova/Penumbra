import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest
@testable import Umbra

/// swift-format and SwiftLint over fake tools, and over the real ones when they are installed.
final class IDESwiftToolsTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    private var suite = ""

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-swift-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        suite = "umbra-swift-tools-\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private var file: URL { root.appendingPathComponent("Sources/F.swift") }

    private func tool(_ name: String, _ script: String, key: String) throws {
        let url = root.appendingPathComponent(name)
        try "#!/bin/sh\n\(script)\n".write(to: url, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        UserDefaults(suiteName: suite)?.set(url.path, forKey: key)
    }

    private func document(_ text: String) -> Document {
        let origin = TextPosition(line: 0, column: 0, utf16Offset: 0)
        return Document(
            url: file, displayName: "F.swift", contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: EditorIntelligence.TextRange(start: origin, end: origin)),
            cursor: Cursor(position: origin), viewport: Viewport(x: 0, y: 0, width: 1, height: 1),
            languageIdentifier: "swift")
    }

    private func formatter(trusted: Bool = true, failures: Failures = Failures()) -> IDESwiftExternalFormattingProvider {
        let root = root
        return IDESwiftExternalFormattingProvider(
            builtIn: SwiftFormattingProvider(), trustedRoot: { _ in trusted ? root : nil },
            onFailure: { await failures.add($0) }, defaultsSuite: suite)
    }

    private actor Failures {
        var messages: [String] = []
        func add(_ message: String) { messages.append(message) }
    }

    private func lintService(trusted: Bool = true) -> IDESwiftLintService {
        let root = root
        return IDESwiftLintService(trustedRoot: { _ in trusted ? root : nil }, defaultsSuite: suite)
    }

    func testConfigurationIsFoundAboveTheFileAndNotAboveTheRoot() throws {
        XCTAssertNil(IDESwiftTools.configuration(named: ".swift-format", for: file, root: root))
        try "{}".write(to: root.appendingPathComponent(".swift-format"), atomically: true, encoding: .utf8)
        XCTAssertNotNil(IDESwiftTools.configuration(named: ".swift-format", for: file, root: root))
        XCTAssertNil(IDESwiftTools.configuration(
            named: ".swift-format", for: file, root: root.appendingPathComponent("Sources")))
    }

    func testSwiftFormatRunsOnlyWithAConfigurationAndTrust() async throws {
        try tool("swift-format", "sed 's/x=1/x = 1/'", key: IDESwiftTools.swiftFormatPathKey)
        let source = "let x=1\n"
        // Automatic with no configuration: the built-in formatter, which leaves this line alone.
        let without = await formatter().formatDocument(document(source))
        XCTAssertFalse(without.contains { $0.replacement.contains("x = 1") })
        try "{}".write(to: root.appendingPathComponent(".swift-format"), atomically: true, encoding: .utf8)
        let untrusted = await formatter(trusted: false).formatDocument(document(source))
        XCTAssertEqual(untrusted.count, without.count)
        let edits = await formatter().formatDocument(document(source))
        XCTAssertEqual(edits.map(\.replacement), [" = "])
    }

    func testAFailingSwiftFormatFallsBackAndSaysWhy() async throws {
        try tool("swift-format", "cat >/dev/null; echo 'bad config' >&2; exit 1", key: IDESwiftTools.swiftFormatPathKey)
        UserDefaults(suiteName: suite)?.set("swiftFormat", forKey: IDESwiftTools.formatterKey)
        let failures = Failures()
        _ = await formatter(failures: failures).formatDocument(document("let x=1\n"))
        let messages = await failures.messages
        XCTAssertEqual(messages, ["bad config"])
    }

    /// The range of `part` in `text`.
    private func range(_ part: String, in text: String) -> EditorIntelligence.TextRange {
        let found = (text as NSString).range(of: part)
        func position(_ offset: Int) -> TextPosition {
            let lines = (text as NSString).substring(to: offset).components(separatedBy: "\n")
            return TextPosition(line: lines.count - 1, column: lines[lines.count - 1].utf16.count, utf16Offset: offset)
        }
        return EditorIntelligence.TextRange(start: position(found.location), end: position(NSMaxRange(found)))
    }

    /// `edits` applied last to first, as the editor does, failing when two overlap.
    private func applying(_ edits: [TextEdit], to text: String) -> String {
        let result = NSMutableString(string: text)
        var following = result.length
        for edit in edits.sorted(by: { $0.range.start.utf16Offset > $1.range.start.utf16Offset }) {
            let start = edit.range.start.utf16Offset, end = edit.range.end.utf16Offset
            XCTAssertLessThanOrEqual(end, following, "edits overlap")
            following = start
            result.replaceCharacters(in: NSRange(location: start, length: end - start), with: edit.replacement)
        }
        return result as String
    }

    func testSelectionsAreOneRunOverTheirWholeLinesAsUTF8Offsets() async throws {
        let log = root.appendingPathComponent("arguments")
        try tool("swift-format", "echo \"$@\" >> '\(log.path)'; cat", key: IDESwiftTools.swiftFormatPathKey)
        UserDefaults(suiteName: suite)?.set("swiftFormat", forKey: IDESwiftTools.formatterKey)
        let source = "let é=1\nlet b=2\nlet c=3\nlet d=4\n"
        let failures = Failures()
        // "let é=1\n" is 9 bytes. The second selection ends at the start of the last, empty line.
        let edits = await formatter(failures: failures).formatSelections(
            in: document(source), ranges: [range("b", in: source), range("d=4\n", in: source)])
        XCTAssertEqual(edits, [])
        let messages = await failures.messages
        XCTAssertEqual(messages, [])
        XCTAssertEqual(
            try String(contentsOf: log, encoding: .utf8),
            "format --assume-filename \(file.path) --offsets 9:16 --offsets 25:32 -\n")
    }

    func testLineRangesTakeInWholeLinesAndWholeMultilineStrings() {
        func ranges(_ parts: String..., in text: String) -> [Range<Int>] {
            IDESwiftExternalFormattingProvider.lineRanges(parts.map { range($0, in: text) }, in: text)
        }
        XCTAssertEqual(ranges("c", "a", in: "let a=1\r\nlet b=2\r\nlet c=3\r\n"), [0 ..< 7, 18 ..< 25])
        XCTAssertEqual(ranges("a=1\nlet", "b=2", in: "let a=1\nlet b=2"), [0 ..< 15], "ranges on one line are joined")
        let string = "let s = \"\"\"\né\n\"\"\"\nlet b=2\n"
        XCTAssertEqual(ranges("é", in: string), [0 ..< 18])
        XCTAssertEqual(ranges("\n\"\"\"", in: string), [0 ..< 18])
        XCTAssertEqual(ranges("b=2", in: string), [19 ..< 26])
        XCTAssertEqual(ranges("b", in: "let s = \"a\"\nlet b=2 // \"\"\"\nlet c=3\n"), [12 ..< 26], "a comment is not a string")
    }

    func testASwiftFormatThatRefusesTheDashIsRunWithoutIt() async throws {
        // What Swift 6.0 and 6.1 do.
        try tool("swift-format", """
        for last; do :; done
        if [ "$last" = "-" ]; then echo "Error: '--assume-filename' is only valid when reading from stdin" >&2; exit 64; fi
        echo 'warning: deprecated' >&2
        sed 's/x=1/x = 1/'
        """, key: IDESwiftTools.swiftFormatPathKey)
        UserDefaults(suiteName: suite)?.set("swiftFormat", forKey: IDESwiftTools.formatterKey)
        let failures = Failures()
        let edits = await formatter(failures: failures).formatDocument(document("let x=1\n"))
        XCTAssertEqual(edits.map(\.replacement), [" = "])
        let messages = await failures.messages
        XCTAssertEqual(messages, [])
    }

    func testEachChangedRunOfLinesIsItsOwnEdit() {
        typealias Provider = IDESwiftExternalFormattingProvider
        let old = "f(a,\nb)\n\nlet untouched = 1\n\ng(c,\nd)\n"
        let new = "f(a, b)\n\nlet untouched = 1\n\ng(c, d)\n"
        let edits = Provider.edits(from: old, to: new)
        XCTAssertEqual(edits.map(\.range.start.line), [0, 5], "the lines between two changes are left alone")
        XCTAssertEqual(applying(edits, to: old), new)
        // Changes at the end of the text, with and without a final line break.
        for (before, after) in [
            ("a\nb", "a\nb\n"), ("a\nb\n\n\n", "a\nb\n"), ("a\nb\nc", "a\nb"), ("a\n b  ", "a\nb\n"), ("a", "b\nc\n"), ("", "a\n")
        ] {
            XCTAssertEqual(applying(Provider.edits(from: before, to: after), to: before), after)
        }
        XCTAssertEqual(Provider.edits(from: old, to: old), [])
    }

    func testCRLFLineEndingsAreKept() {
        let old = "let a=1\r\nf(b,\r\nc)\r\nlet d = 1\r\n"
        let edits = IDESwiftExternalFormattingProvider.edits(from: old, to: "let a = 1\nf(b, c)\nlet d = 1\n")
        XCTAssertEqual(applying(edits, to: old), "let a = 1\r\nf(b, c)\r\nlet d = 1\r\n")
    }

    func testLintOutputBecomesDiagnostics() throws {
        let json = Data(#"""
        [{"line":2,"character":9,"reason":"short","rule_id":"identifier_name","severity":"Warning"},
         {"line":1,"character":null,"reason":"whole","rule_id":"x","severity":"Error"}]
        """#.utf8)
        let diagnostics = try XCTUnwrap(SwiftLintOutput.diagnostics(from: json, text: "struct S {\n    let ab = 1\n}\n"))
        XCTAssertEqual(diagnostics.map(\.code), ["identifier_name", "x"])
        XCTAssertEqual(diagnostics[0].range.start.utf16Offset, 19)
        XCTAssertEqual(diagnostics[0].range.end.utf16Offset, 21)
        XCTAssertEqual(diagnostics[1].severity, .error)
        XCTAssertNil(SwiftLintOutput.diagnostics(from: Data("crash".utf8), text: ""))
        XCTAssertEqual(SwiftLintOutput.fixedText(from: "let a = 1\n\n"), "let a = 1\n")
    }

    func testLintFindingsStandForTheLintedTextOnly() async throws {
        try tool("swiftlint", #"""
        cat >/dev/null
        echo '[{"line":1,"character":5,"reason":"short","rule_id":"identifier_name","severity":"Warning"}]'
        """#, key: IDESwiftTools.swiftLintPathKey)
        let service = lintService()
        // Automatic without a configuration does nothing.
        let skipped = await service.lint(url: file, text: "let a = 1\n")
        XCTAssertFalse(skipped)
        try "".write(to: root.appendingPathComponent(".swiftlint.yml"), atomically: true, encoding: .utf8)
        let changed = await service.lint(url: file, text: "let a = 1\n")
        XCTAssertTrue(changed)
        let fresh = await service.diagnosticsWithFreshness(for: document("let a = 1\n"))
        XCTAssertEqual(fresh.diagnostics.map(\.code), ["identifier_name"])
        let stale = await service.diagnosticsWithFreshness(for: document("let a = 12\n"))
        XCTAssertEqual(stale.diagnostics, [])
        XCTAssertEqual(stale.staleSources, ["swiftlint"])
        let untrusted = await lintService(trusted: false).lint(url: file, text: "let a = 1\n")
        XCTAssertFalse(untrusted)
    }

    func testRealSwiftFormatOnTheDocumentAndOnSelections() async throws {
        guard await IDESwiftTools.swiftFormat() != nil else { throw XCTSkip("Needs swift-format.") }
        try #"{"version": 1}"#.write(to: root.appendingPathComponent(".swift-format"), atomically: true, encoding: .utf8)
        let failures = Failures()
        let formatter = formatter(failures: failures)
        let source = "let é=1\nlet b=2\nlet c=3\nstruct S{let d=4}\nlet e=5\n"
        let whole = await formatter.formatDocument(document(source))
        XCTAssertEqual(applying(whole, to: source), "let é = 1\nlet b = 2\nlet c = 3\nstruct S { let d = 4 }\nlet e = 5\n")
        let one = await formatter.formatSelection(in: document(source), range: range("b", in: source))
        XCTAssertEqual(applying(one, to: source), "let é=1\nlet b = 2\nlet c=3\nstruct S{let d=4}\nlet e=5\n")
        let two = await formatter.formatSelections(
            in: document(source), ranges: [range("é", in: source), range("struct", in: source)])
        XCTAssertEqual(applying(two, to: source), "let é = 1\nlet b=2\nlet c=3\nstruct S { let d = 4 }\nlet e=5\n")
        // Selecting the end of a multi-line string formats all of it: its text moves with its delimiter.
        let string = "func f() -> String {\n  return \"\"\"\n  a\n  b\n  \"\"\"\n}\nlet x=1\n"
        let end = await formatter.formatSelections(
            in: document(string), ranges: [range("a", in: string), range("  \"\"\"\n}", in: string)])
        XCTAssertEqual(
            applying(end, to: string), "func f() -> String {\n  return \"\"\"\n    a\n    b\n    \"\"\"\n}\nlet x=1\n")
        let messages = await failures.messages
        XCTAssertEqual(messages, [])
    }

    func testRealSwiftLintAndSwiftFormat() async throws {
        guard IDESwiftTools.swiftLint() != nil, await IDESwiftTools.swiftFormat() != nil else {
            throw XCTSkip("Needs swiftlint and swift-format.")
        }
        try "".write(to: root.appendingPathComponent(".swiftlint.yml"), atomically: true, encoding: .utf8)
        try #"{"version": 1}"#.write(to: root.appendingPathComponent(".swift-format"), atomically: true, encoding: .utf8)
        let source = "let value = 1;\n"
        let service = lintService()
        _ = await service.lint(url: file, text: source)
        XCTAssertEqual(service.findings(url: file, text: source)?.map(\.code), ["trailing_semicolon"])
        let fixed = await service.fixed(url: file, text: source)
        XCTAssertEqual(fixed, "let value = 1\n")
        let failures = Failures()
        let edits = await formatter(failures: failures).formatDocument(document("struct S{let x=1}\n"))
        let messages = await failures.messages
        XCTAssertEqual(messages, [])
        XCTAssertFalse(edits.isEmpty)
    }
}
