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
