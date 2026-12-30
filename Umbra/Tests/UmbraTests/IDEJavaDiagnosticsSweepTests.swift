import EditorIntelligence
import Foundation
import XCTest

@testable import JavaIntelligence
@testable import Umbra

/// Opens a Java project that compiles in a real window, then asks the editor's own diagnostics (syntax, `javac`
/// and inspections, merged as the editor merges them) about every source file and writes what they report. Every
/// error on such a project is a false one.
///
/// Opt-in: set `UMBRA_SWEEP_PROJECT` to the project folder (a scratch copy, Gradle syncs it) and
/// `UMBRA_SWEEP_REPORT` to the JSON file to write. `UMBRA_SWEEP_JDK` selects the JDK.
@MainActor
final class IDEJavaDiagnosticsSweepTests: XCTestCase {
    private struct Finding: Encodable {
        let file: String
        let line: Int
        let column: Int
        let severity: String
        let source: String
        let code: String
        let message: String
    }

    private struct Report: Encodable {
        var files = 0
        /// Files `javac` could not check.
        var unchecked: [String] = []
        /// Files whose missing-class checks could not run.
        var unresolved: [String: String] = [:]
        var findings: [Finding] = []
        var seconds = 0.0
    }

    func testSweep() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let project = environment["UMBRA_SWEEP_PROJECT"], let output = environment["UMBRA_SWEEP_REPORT"] else {
            throw XCTSkip("Set UMBRA_SWEEP_PROJECT and UMBRA_SWEEP_REPORT.")
        }
        IDEWorkspace.isSessionPersistenceEnabled = false
        defer { IDEWorkspace.isSessionPersistenceEnabled = true }
        let root = URL(filePath: project).resolvingSymlinksInPath()
        IDESharedServices.shared.gradleTrust.setTrusted(true, for: root)
        defer { IDESharedServices.shared.gradleTrust.setTrusted(false, for: root) }
        let workspace = IDEWorkspace()
        defer { workspace.teardown() }
        if let jdkPath = environment["UMBRA_SWEEP_JDK"] {
            let jdk = try XCTUnwrap(JDKLocator().installation(atUserSelected: URL(filePath: jdkPath)))
            workspace.javaSupport.jdk.chooseAsDefault(jdk)
        }
        workspace.bootstrap()
        workspace.openProjectFolder(root)
        let start = ContinuousClock.now
        let support = workspace.javaSupport
        try await waitUntil("the Gradle sync", seconds: 1_200) {
            if case .failed(let summary) = workspace.gradle.syncState {
                XCTFail("Gradle sync failed: \(summary)")
                return true
            }
            return support.projectModel != nil && !workspace.gradle.syncState.isSyncing && support.compilerState == .ready
        }
        let files = sources(of: try XCTUnwrap(support.projectModel))
        XCTAssertFalse(files.isEmpty, "no sources in the model")
        let probe = try XCTUnwrap(files.first)
        try await waitUntil("indexing", seconds: 900) {
            guard !support.activity.isActive(.javaSources), !support.activity.isActive(.javaDependencies) else {
                return false
            }
            return await support.resolutionStatus(for: probe) == .complete
        }

        var report = Report()
        report.files = files.count
        await sweep(
            files, root: root, support: support,
            showsProgress: environment["UMBRA_SWEEP_PROGRESS"] == "1", into: &report
        )
        report.seconds = seconds(since: start)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(report).write(to: URL(filePath: output))
        let errors = report.findings.filter { $0.severity == "error" }.count
        print("SWEEP \(root.lastPathComponent): \(report.files) files, \(errors) errors, \(report.unchecked.count) unchecked")
    }

    private func sweep(
        _ files: [URL], root: URL, support: IDEJavaSupport, showsProgress: Bool, into report: inout Report
    ) async {
        for (index, file) in files.enumerated() {
            if showsProgress {
                let relative = String(file.path.dropFirst(root.path.count + 1))
                progress("SWEEP [\(index + 1)/\(files.count)] \(relative)")
            }
            await check(file, root: root, support: support, into: &report)
        }
    }

    private func check(_ file: URL, root: URL, support: IDEJavaSupport, into report: inout Report) async {
        let relative = String(file.path.dropFirst(root.path.count + 1))
        guard let text = try? String(contentsOf: file, encoding: .utf8) else {
            report.unchecked.append(relative)
            return
        }
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        let document = Document(
            url: file, displayName: file.lastPathComponent, contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: TextRange(start: position, end: position)), cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 800, height: 600), languageIdentifier: "java"
        )
        if await support.compilerDiagnostics.freshDiagnostics(for: document) == nil {
            report.unchecked.append(relative)
        }
        await support.inspectionService.analyzeNow(document)
        if let readiness = await support.inspectionService.resolutionReadiness(for: file),
           await support.inspectionService.isResolutionPending(for: file) {
            report.unresolved[relative] = String(describing: readiness)
        }
        let merged = JavaSyntaxAwareDiagnostics(
            syntax: JavaSyntaxDiagnostics.provider(cache: support.inspectionService.documentParseCache),
            compiler: support.compilerDiagnostics, inspections: support.inspectionService
        )
        for diagnostic in await merged.diagnostics(for: document)
        where diagnostic.severity == .error || diagnostic.severity == .warning {
            report.findings.append(Finding(
                file: relative, line: diagnostic.range.start.line + 1, column: diagnostic.range.start.column + 1,
                severity: diagnostic.severity == .error ? "error" : "warning", source: diagnostic.source ?? "",
                code: diagnostic.code ?? "", message: diagnostic.message
            ))
        }
    }

    /// Every Java file of the model's source sets, without build output.
    private func sources(of model: JavaGradleProjectModel) -> [URL] {
        var files: Set<URL> = []
        let directories = model.subprojects.flatMap { $0.sourceSets.flatMap(\.sourceDirs) }
        for directory in directories where !directory.path.contains("/build/") {
            let found = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
            while let url = found?.nextObject() as? URL {
                if url.pathExtension == "java", !model.isSourceFileExcluded(url) {
                    files.insert(url.resolvingSymlinksInPath())
                }
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    private func progress(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    private func seconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    private func waitUntil(_ what: String, seconds: Int, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while await !condition() {
            if ContinuousClock.now > deadline {
                XCTFail("Timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }
}
