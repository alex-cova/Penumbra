import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// A launcher that never starts a process: it reads the buffer `javac` was told to compile and
/// answers from a closure, so tests control the compiler's output and timing.
private actor FakeJavacLauncher: GradleProcessLaunching {
    typealias Responder = @Sendable (_ bufferPath: String, _ bufferText: String, _ call: Int) async throws -> GradleCommandResult

    private let responder: Responder
    private(set) var launchCount = 0
    private(set) var arguments: [[String]] = []

    init(_ responder: @escaping Responder) { self.responder = responder }

    func launch(_ command: GradleCommand, timeout: Duration, output: GradleOutputHandler?) async throws -> GradleCommandResult {
        launchCount += 1
        let call = launchCount
        arguments.append(command.arguments)
        let path = command.arguments.last ?? ""
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        return try await responder(path, text, call)
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(URL, [Diagnostic])] = []
    func append(_ url: URL, _ diagnostics: [Diagnostic]) { lock.lock(); stored.append((url, diagnostics)); lock.unlock() }
    var results: [(URL, [Diagnostic])] { lock.lock(); defer { lock.unlock() }; return stored }
}

/// Holds the first compile inside the launcher until the test releases it, so a same-text
/// refresh lands while the compile is still running.
private actor CompileGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if released {
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

final class JavaCompilerDiagnosticsServiceTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories = []
        super.tearDown()
    }

    private func makeConfiguration(kind: JavacProjectKind = .plainFolder) throws -> JavaCompilerDiagnosticsService.Configuration {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("javac-svc-\(UUID().uuidString)")
        directories.append(root)
        let home = root.appendingPathComponent("jdk")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let javac = home.appendingPathComponent("bin/javac")
        try "#!/bin/sh\n".write(to: javac, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: javac.path)
        return .init(
            kind: kind,
            jdk: JDKInstallation(home: home, featureVersion: 21, versionString: "21.0.1", vendor: nil),
            projectRoot: root,
            workDirectory: root.appendingPathComponent("work")
        )
    }

    private func makeDocument(text: String, version: Int = 0, url: URL = URL(fileURLWithPath: "/proj/Foo.java"), language: String = "java") -> Document {
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        return Document(
            id: DocumentID(), url: url, displayName: url.lastPathComponent,
            contentSnapshot: TextSnapshot(version: version, text: text),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: language
        )
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: @escaping () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for condition")
    }

    func testMapsCompilerOutputToDiagnosticRanges() async throws {
        let text = "class Foo {\n    Strin x;\n}\n"
        let launcher = FakeJavacLauncher { path, _, _ in
            .init(exitCode: 1, stdout: "", stderr: """
            \(path):2: error: cannot find symbol
                Strin x;
                ^
              symbol:   class Strin
              location: class Foo
            1 error
            """)
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .milliseconds(10))
        let box = ResultBox()
        await service.setResultHandler { box.append($0, $1) }
        await service.configure(try makeConfiguration())

        await service.compileNow(makeDocument(text: text))
        try await waitUntil { !box.results.isEmpty }

        let diagnostics = try XCTUnwrap(box.results.first?.1)
        XCTAssertEqual(diagnostics.count, 1)
        let diagnostic = diagnostics[0]
        XCTAssertEqual(diagnostic.severity, .error)
        XCTAssertEqual(diagnostic.source, "javac")
        XCTAssertTrue(diagnostic.message.hasPrefix("cannot find symbol"))
        XCTAssertEqual(diagnostic.range.start.line, 1)
        XCTAssertEqual(diagnostic.range.start.column, 4)
        let range = NSRange(location: diagnostic.range.start.utf16Offset, length: diagnostic.range.end.utf16Offset - diagnostic.range.start.utf16Offset)
        XCTAssertEqual((text as NSString).substring(with: range), "Strin")
    }

    func testDependencySourceIsNeverCompiled() async throws {
        let launcher = FakeJavacLauncher { _, _, _ in .init(exitCode: 1, stdout: "", stderr: "") }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .milliseconds(1))
        await service.configure(try makeConfiguration())
        let library = makeDocument(
            text: "class Broken {",
            url: URL(fileURLWithPath: "/cache/JavaIndex/attached-sources/ab12/org/x/Foo.java")
        )

        await service.compileNow(library, force: true)
        let diagnostics = await service.diagnostics(for: library)
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(diagnostics.isEmpty)
        let covered = await service.covers(library)
        XCTAssertFalse(covered)
        let launches = await launcher.launchCount
        XCTAssertEqual(launches, 0)
    }

    // MARK: - freshDiagnostics

    func testFreshDiagnosticsWaitsForTheCompileOfExactlyThisText() async throws {
        let launcher = FakeJavacLauncher { path, text, _ in
            text.contains("Strin ")
                ? .init(exitCode: 1, stdout: "", stderr: "\(path):1: error: cannot find symbol\nStrin x;\n^\n1 error\n")
                : .init(exitCode: 0, stdout: "", stderr: "")
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .seconds(60))
        await service.configure(try makeConfiguration())

        let brokenResult = await service.freshDiagnostics(for: makeDocument(text: "Strin x;"))
        let broken = try XCTUnwrap(brokenResult)
        XCTAssertEqual(broken.count, 1)
        XCTAssertEqual(broken[0].severity, .error)
        // Same file, new text: the answer is for the new text, never the previous one.
        let fixedResult = await service.freshDiagnostics(for: makeDocument(text: "String x;"))
        let fixed = try XCTUnwrap(fixedResult)
        XCTAssertTrue(fixed.isEmpty)
    }

    func testFreshDiagnosticsServesTheCacheForUnchangedTextAndSupersedesAQueuedCompile() async throws {
        let launcher = FakeJavacLauncher { _, _, _ in .init(exitCode: 0, stdout: "", stderr: "") }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .seconds(60))
        await service.configure(try makeConfiguration())
        let document = makeDocument(text: "class Foo {}")

        // The editor queued an idle compile of this text; the agent doesn't wait a minute for it.
        _ = await service.diagnostics(for: document)
        let first = await service.freshDiagnostics(for: document)
        XCTAssertNotNil(first)
        let afterFirst = await launcher.launchCount
        XCTAssertEqual(afterFirst, 1)
        let second = await service.freshDiagnostics(for: document)
        XCTAssertNotNil(second)
        let afterSecond = await launcher.launchCount
        XCTAssertEqual(afterSecond, 1, "unchanged text is answered from the cache")
    }

    func testFreshDiagnosticsIsNilWhenNothingCouldBeChecked() async throws {
        let launcher = FakeJavacLauncher { _, _, _ in .init(exitCode: 0, stdout: "", stderr: "") }
        let service = JavaCompilerDiagnosticsService(launcher: launcher)
        let unconfigured = await service.freshDiagnostics(for: makeDocument(text: "class Foo {}"))
        XCTAssertNil(unconfigured, "no project or JDK is not the same as no problems")

        await service.configure(try makeConfiguration())
        let notJava = await service.freshDiagnostics(for: makeDocument(text: "x", url: URL(fileURLWithPath: "/proj/a.txt"), language: "plaintext"))
        XCTAssertNil(notJava)

        let crashing = FakeJavacLauncher { _, _, _ in .init(exitCode: 139, stdout: "", stderr: "") }
        let failing = JavaCompilerDiagnosticsService(launcher: crashing)
        await failing.configure(try makeConfiguration())
        let failed = await failing.freshDiagnostics(for: makeDocument(text: "class Foo {}"))
        XCTAssertNil(failed, "a compiler that did not run must not read as a clean file")
    }

    func testCompilesTheEditorsTextNotTheFileOnDisk() async throws {
        let launcher = FakeJavacLauncher { _, bufferText, _ in
            XCTAssertEqual(bufferText, "class Unsaved {}")
            return .init(exitCode: 0, stdout: "", stderr: "")
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher)
        await service.configure(try makeConfiguration())
        await service.compileNow(makeDocument(text: "class Unsaved {}"))
        try await waitUntil { await launcher.launchCount == 1 }
    }

    func testUnchangedTextIsServedFromCacheWithoutRecompiling() async throws {
        let launcher = FakeJavacLauncher { path, _, _ in
            .init(exitCode: 1, stdout: "", stderr: "\(path):1: error: boom\nclass Foo {}\n^\n1 error\n")
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .milliseconds(10))
        let box = ResultBox()
        await service.setResultHandler { box.append($0, $1) }
        await service.configure(try makeConfiguration())
        let document = makeDocument(text: "class Foo {}")

        await service.compileNow(document)
        try await waitUntil { !box.results.isEmpty }

        let served = await service.diagnostics(for: document)
        XCTAssertEqual(served.map(\.message), ["boom"])
        await service.compileNow(document)
        try await Task.sleep(nanoseconds: 100_000_000)
        let launches = await launcher.launchCount
        XCTAssertEqual(launches, 1)
    }

    func testForcedCompileRerunsForUnchangedText() async throws {
        let launcher = FakeJavacLauncher { _, _, _ in .init(exitCode: 0, stdout: "", stderr: "") }
        let service = JavaCompilerDiagnosticsService(launcher: launcher)
        let box = ResultBox()
        await service.setResultHandler { box.append($0, $1) }
        await service.configure(try makeConfiguration())
        let document = makeDocument(text: "class Foo {}")

        await service.compileNow(document)
        try await waitUntil { box.results.count == 1 }
        await service.compileNow(document, force: true)
        try await waitUntil { box.results.count == 2 }
        let launches = await launcher.launchCount
        XCTAssertEqual(launches, 2)
    }

    func testDiagnosticsForEditedTextReturnsPreviousResultAndSchedulesCompile() async throws {
        let launcher = FakeJavacLauncher { path, text, _ in
            let message = text.contains("second") ? "second problem" : "first problem"
            return .init(exitCode: 1, stdout: "", stderr: "\(path):1: error: \(message)\nx\n^\n1 error\n")
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .milliseconds(10))
        let box = ResultBox()
        await service.setResultHandler { box.append($0, $1) }
        await service.configure(try makeConfiguration())

        await service.compileNow(makeDocument(text: "class Foo { /* first */ }"))
        try await waitUntil { box.results.count == 1 }

        let edited = makeDocument(text: "class Foo { /* second */ }", version: 1)
        let immediate = await service.diagnostics(for: edited)
        XCTAssertEqual(immediate.map(\.message), ["first problem"], "stale result stays until the new compile lands")
        try await waitUntil { box.results.count == 2 }
        XCTAssertEqual(box.results[1].1.map(\.message), ["second problem"])
    }

    func testSupersededCompileIsCancelledAndNeverDelivered() async throws {
        let launcher = FakeJavacLauncher { path, text, _ in
            if text.contains("slow") {
                try await Task.sleep(for: .seconds(10)) // throws when the service cancels it
            }
            return .init(exitCode: 1, stdout: "", stderr: "\(path):1: error: fresh\nx\n^\n1 error\n")
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .milliseconds(30))
        let box = ResultBox()
        await service.setResultHandler { box.append($0, $1) }
        await service.configure(try makeConfiguration())

        _ = await service.diagnostics(for: makeDocument(text: "class Foo { /* slow */ }", version: 0))
        try await waitUntil { await launcher.launchCount == 1 }
        _ = await service.diagnostics(for: makeDocument(text: "class Foo { /* fast */ }", version: 1))
        try await waitUntil { !box.results.isEmpty }
        try await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(box.results.count, 1)
        XCTAssertEqual(box.results[0].1.map(\.message), ["fresh"])
    }

    func testSameHashIdleRefreshDoesNotRestartARunningCompile() async throws {
        let gate = CompileGate()
        let launcher = FakeJavacLauncher { path, _, call in
            if call == 1 { await gate.wait() }
            return .init(exitCode: 1, stdout: "", stderr: "\(path):1: error: boom\nx\n^\n1 error\n")
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .zero)
        let box = ResultBox()
        await service.setResultHandler { box.append($0, $1) }
        await service.configure(try makeConfiguration())
        let document = makeDocument(text: "class Foo {}")

        _ = await service.diagnostics(for: document)
        try await waitUntil { await launcher.launchCount == 1 }
        // Same text while the compile runs: the idle refresh and the unforced compile join
        // it instead of restarting it.
        _ = await service.diagnostics(for: document)
        await service.compileNow(document)
        try await Task.sleep(nanoseconds: 200_000_000)
        let launches = await launcher.launchCount
        XCTAssertEqual(launches, 1)

        await gate.release()
        try await waitUntil { box.results.count == 1 }
        // A forced compile restarts even for unchanged text.
        await service.compileNow(document, force: true)
        try await waitUntil { await launcher.launchCount == 2 }
    }

    func testEditedTextIsMarkedJavacStaleUntilTheCompileLands() async throws {
        let launcher = FakeJavacLauncher { path, _, _ in
            .init(exitCode: 1, stdout: "", stderr: "\(path):1: error: boom\nx\n^\n1 error\n")
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .milliseconds(10))
        await service.configure(try makeConfiguration())
        let document = makeDocument(text: "class Foo {}")
        await service.compileNow(document)
        try await waitUntil { await service.isFresh(document) }

        let (freshDiagnostics, freshStale) = await service.diagnosticsWithFreshness(for: document)
        XCTAssertEqual(freshStale, [])
        XCTAssertEqual(freshDiagnostics.map(\.message), ["boom"])

        let edited = makeDocument(text: "class Foo { /* typed */ }", version: 1)
        let (staleDiagnostics, stale) = await service.diagnosticsWithFreshness(for: edited)
        XCTAssertEqual(stale, ["javac"])
        XCTAssertEqual(staleDiagnostics.map(\.message), ["boom"])

        try await waitUntil { await service.isFresh(edited) }
        let (_, landedStale) = await service.diagnosticsWithFreshness(for: edited)
        XCTAssertEqual(landedStale, [])
    }

    func testResetDropsInFlightResults() async throws {
        // The first compile ignores its cancellation and succeeds after `reset`, as a javac that was about to exit does.
        let gate = CompileGate()
        let launcher = FakeJavacLauncher { path, _, call in
            if call == 1 { await gate.wait() }
            return .init(exitCode: 1, stdout: "", stderr: "\(path):1: error: compile \(call)\nx\n^\n1 error\n")
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher)
        let box = ResultBox()
        await service.setResultHandler { box.append($0, $1) }
        await service.configure(try makeConfiguration())

        await service.compileNow(makeDocument(text: "class Foo {}"))
        try await waitUntil { await launcher.launchCount == 1 }
        await service.reset()
        let enabled = await service.isEnabled
        XCTAssertFalse(enabled)
        await gate.release()

        // Another file's compile, started once the old one can finish: by the time its result lands, so would the old one's.
        await service.configure(try makeConfiguration())
        await service.compileNow(makeDocument(text: "class Bar {}", url: URL(fileURLWithPath: "/proj/Bar.java")))
        try await waitUntil { !box.results.isEmpty }
        XCTAssertEqual(box.results.flatMap(\.1).map(\.message), ["compile 2"], "the compile that was running at the reset still published")
    }

    func testUnconfiguredServiceNeverLaunches() async throws {
        let launcher = FakeJavacLauncher { _, _, _ in .init(exitCode: 0, stdout: "", stderr: "") }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .milliseconds(5))

        await service.compileNow(makeDocument(text: "class Foo {}"))
        let served = await service.diagnostics(for: makeDocument(text: "class Foo {}"))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(served.isEmpty)
        let unconfiguredLaunches = await launcher.launchCount
        XCTAssertEqual(unconfiguredLaunches, 0)

        await service.configure(try makeConfiguration())
        await service.configure(nil)
        await service.compileNow(makeDocument(text: "class Foo {}"))
        try await Task.sleep(nanoseconds: 100_000_000)
        let disabledLaunches = await launcher.launchCount
        XCTAssertEqual(disabledLaunches, 0)
    }

    func testNonJavaDocumentsAreIgnored() async throws {
        let launcher = FakeJavacLauncher { _, _, _ in .init(exitCode: 0, stdout: "", stderr: "") }
        let service = JavaCompilerDiagnosticsService(launcher: launcher)
        await service.configure(try makeConfiguration())
        await service.compileNow(makeDocument(text: "fn main() {}", url: URL(fileURLWithPath: "/proj/main.rs"), language: "rust"))
        try await Task.sleep(nanoseconds: 100_000_000)
        let launches = await launcher.launchCount
        XCTAssertEqual(launches, 0)
    }

    func testFailedInvocationKeepsThePreviousResult() async throws {
        let launcher = FakeJavacLauncher { path, text, _ in
            if text.contains("crash") {
                return .init(exitCode: 3, stdout: "", stderr: "internal error")
            }
            return .init(exitCode: 1, stdout: "", stderr: "\(path):1: error: real\nx\n^\n1 error\n")
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .milliseconds(10))
        let box = ResultBox()
        await service.setResultHandler { box.append($0, $1) }
        await service.configure(try makeConfiguration())

        await service.compileNow(makeDocument(text: "class Foo {}"))
        try await waitUntil { box.results.count == 1 }
        await service.compileNow(makeDocument(text: "class Foo { /* crash */ }", version: 1))
        try await waitUntil { await launcher.launchCount == 2 }
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(box.results.count, 1, "a crashed javac must not be reported as a clean file")
    }

    func testMessagesAboutOtherFilesAreDropped() {
        let compiled = URL(fileURLWithPath: "/work/src/Foo.java")
        let messages = [
            JavacMessage(file: "/work/src/Foo.java", line: 1, column: 0, severity: .error, message: "mine"),
            JavacMessage(file: "/proj/Other.java", line: 1, column: 0, severity: .error, message: "theirs"),
            JavacMessage(file: nil, line: 0, column: nil, severity: .warning, message: "[options] noise"),
            JavacMessage(file: nil, line: 0, column: nil, severity: .error, message: "release not supported")
        ]
        let diagnostics = JavaCompilerDiagnosticsService.diagnostics(from: messages, compiledFile: compiled, text: "class Foo {}")
        XCTAssertEqual(diagnostics.map(\.message), ["mine", "release not supported"])
    }

    func testCategoryPrefixBecomesCode() {
        let compiled = URL(fileURLWithPath: "/work/src/Foo.java")
        let messages = [JavacMessage(file: compiled.path, line: 1, column: 0, severity: .warning, message: "[deprecation] old() is deprecated")]
        let diagnostic = JavaCompilerDiagnosticsService.diagnostics(from: messages, compiledFile: compiled, text: "old();").first
        XCTAssertEqual(diagnostic?.code, "deprecation")
        XCTAssertEqual(diagnostic?.message, "old() is deprecated")
        XCTAssertEqual(diagnostic?.severity, .warning)
    }

    func testRangeMappingAtEndOfLineAndWithoutColumn() {
        let table = LineTable("int x = 1\n    foo();\r\nend")
        // Column at the end of line 0 ("';' expected") steps back onto the last character.
        XCTAssertEqual(table.range(line: 0, column: 9).start, 8)
        XCTAssertEqual(table.range(line: 0, column: 9).end, 9)
        // No column: the line without its indentation, and CRLF isn't part of it.
        let line1 = table.range(line: 1, column: nil)
        XCTAssertEqual(line1.start, 14)
        XCTAssertEqual(line1.end, 20)
        // A line beyond the end clamps to the last line.
        XCTAssertEqual(table.position(atOffset: table.range(line: 99, column: 0).start).line, 2)
    }
    // MARK: - Analyzed state and dependency epoch

    func testCleanCompileIsAttributedAndParseErrorIsNot() async throws {
        let launcher = FakeJavacLauncher { path, text, _ in
            if text.contains("broken") {
                return .init(exitCode: 1, stdout: "", stderr: "\(path):1: error: ';' expected\nclass Broken {\n^\n1 error\n")
            }
            return .init(exitCode: 0, stdout: "", stderr: "")
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher)
        await service.configure(try makeConfiguration())
        let clean = await service.freshReport(for: makeDocument(text: "class Clean {}"))
        XCTAssertEqual(clean?.analyzed, true)
        let broken = await service.freshReport(for: makeDocument(text: "class Broken { /* broken */ }"))
        XCTAssertEqual(broken?.analyzed, false, "a parse error means javac did not attribute the file")
    }

    func testDependencyChangeMakesCachedResultsStaleAndRecompiles() async throws {
        let launcher = FakeJavacLauncher { path, _, call in
            if call == 1 {
                return .init(exitCode: 1, stdout: "", stderr: "\(path):1: error: cannot find symbol\nFoo f;\n^\n1 error\n")
            }
            return .init(exitCode: 0, stdout: "", stderr: "")
        }
        let service = JavaCompilerDiagnosticsService(launcher: launcher, idleDelay: .seconds(60))
        await service.configure(try makeConfiguration())
        let document = makeDocument(text: "class Foo {}")
        let first = await service.freshDiagnostics(for: document)
        XCTAssertEqual(first?.count, 1)
        let fresh = await service.isFresh(document)
        XCTAssertTrue(fresh)

        await service.noteDependenciesChanged()
        let stale = await service.isFresh(document)
        XCTAssertFalse(stale)
        let snapshot = await service.snapshot(for: document)
        XCTAssertFalse(snapshot.isFresh)
        XCTAssertEqual(snapshot.diagnostics.count, 1, "the old rows stay until the new result lands")

        let second = await service.freshDiagnostics(for: document)
        XCTAssertEqual(second, [])
        let launches = await launcher.launchCount
        XCTAssertEqual(launches, 2)
    }

}
