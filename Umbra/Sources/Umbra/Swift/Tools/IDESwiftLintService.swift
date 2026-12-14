import EditorIntelligence
import Foundation
import SwiftIntelligence

/// SwiftLint's findings for the window's Swift files. A file is linted after a save or an open,
/// never on a keystroke; the findings stand for exactly the text that was linted.
final class IDESwiftLintService: DiagnosticProvider, @unchecked Sendable {
    let name = SwiftLintOutput.diagnosticSource

    /// The trusted project folder holding a file, or nil, in which case nothing runs.
    let trustedRoot: @Sendable (URL) async -> URL?
    private let defaultsSuite: String?
    private let lock = NSLock()
    private var results: [URL: (textHash: Int, diagnostics: [Diagnostic])] = [:]
    /// Bumped by each request, so a slow older run cannot replace a newer one.
    private var generations: [URL: Int] = [:]

    init(trustedRoot: @escaping @Sendable (URL) async -> URL?, defaultsSuite: String? = nil) {
        self.trustedRoot = trustedRoot
        self.defaultsSuite = defaultsSuite
    }

    private var defaults: UserDefaults { defaultsSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard }

    /// The tool, the folder to run it in and its configuration arguments, when SwiftLint applies to `url`.
    private func invocation(for url: URL) async -> (tool: String, directory: URL, arguments: [String])? {
        let choice = IDESwiftTools.lintChoice(defaults)
        guard choice != .off, let root = await trustedRoot(url) else { return nil }
        let config = IDESwiftTools.configuration(named: IDESwiftTools.lintConfigName, for: url, root: root)
        guard choice == .on || config != nil, let tool = IDESwiftTools.swiftLint(defaults: defaults) else { return nil }
        return (tool, config?.deletingLastPathComponent() ?? root, config.map { ["--config", $0.path] } ?? [])
    }

    /// Lints `text` as `url`. Returns whether the stored findings changed.
    @discardableResult
    func lint(url: URL, text: String) async -> Bool {
        let key = url.standardizedFileURL
        let generation = lock.withLock {
            generations[key, default: 0] += 1
            return generations[key, default: 0]
        }
        var diagnostics: [Diagnostic]?
        if text.utf8.count <= SwiftInspectionService.maximumUTF8Length, let run = await invocation(for: url) {
            let arguments = ["lint", "--reporter", "json", "--quiet", "--use-stdin"] + run.arguments
            if let output = await IDESwiftTools.run(run.tool, arguments, input: text, directory: run.directory) {
                diagnostics = SwiftLintOutput.diagnostics(from: Data(output.stdout.utf8), text: text)
            }
        }
        return lock.withLock {
            guard generations[key] == generation, !Task.isCancelled else { return false }
            let previous = results[key]
            results[key] = diagnostics.map { (text.hashValue, $0) }
            return previous != nil || diagnostics != nil
        }
    }

    /// The findings for exactly this text.
    func findings(url: URL, text: String) -> [Diagnostic]? {
        lock.withLock {
            guard let stored = results[url.standardizedFileURL], stored.textHash == text.hashValue else { return nil }
            return stored.diagnostics
        }
    }

    func diagnostics(for document: Document) async -> [Diagnostic] {
        await diagnosticsWithFreshness(for: document).diagnostics
    }

    func diagnosticsWithFreshness(for document: Document) async -> (diagnostics: [Diagnostic], staleSources: Set<String>) {
        guard document.languageIdentifier == SwiftAnalysis.languageIdentifier, let url = document.url,
              !document.contentSnapshot.isElided,
              lock.withLock({ results[url.standardizedFileURL] != nil })
        else { return ([], []) }
        // Older text: the last markers stay, shifted by the editor, until the next save.
        guard let diagnostics = findings(url: url, text: document.text) else {
            return ([], [SwiftLintOutput.diagnosticSource])
        }
        return (diagnostics, [])
    }

    /// The whole file as `swiftlint --fix` leaves it, or nil when it changes nothing.
    func fixed(url: URL, text: String) async -> String? {
        guard let run = await invocation(for: url),
              let output = await IDESwiftTools.run(
                  run.tool, ["--fix", "--use-stdin"] + run.arguments, input: text, directory: run.directory),
              output.succeeded, !output.stdout.isEmpty else { return nil }
        let fixed = SwiftLintOutput.fixedText(from: output.stdout)
        return fixed == text ? nil : fixed
    }
}

/// The native ⌥↩ actions, plus "Fix file with SwiftLint" while the file has SwiftLint findings.
struct IDESwiftLintCodeActionProvider: CodeActionProviding {
    static let title = "Fix file with SwiftLint"

    let base: SwiftCodeActionProvider
    let lint: IDESwiftLintService

    func codeActions(for document: Document, at position: TextPosition, diagnostics: [Diagnostic]) async -> [CodeAction] {
        var actions = await base.codeActions(for: document, at: position, diagnostics: diagnostics)
        guard document.languageIdentifier == SwiftAnalysis.languageIdentifier, let url = document.url else { return actions }
        let text = document.text
        guard lint.findings(url: url, text: text)?.isEmpty == false,
              let fixed = await lint.fixed(url: url, text: text) else { return actions }
        let edits = SwiftFormattingProvider.edits(from: text, to: fixed)
        if !edits.isEmpty { actions.append(CodeAction(title: Self.title, kind: "source.fixAll", edits: edits)) }
        return actions
    }

    func bulb(for document: Document, at position: TextPosition, diagnostics: [Diagnostic]) async -> CodeActionBulb {
        await base.bulb(for: document, at: position, diagnostics: diagnostics)
    }
}

/// Drops a built-in inspection that SwiftLint reports too, on the same line, when the user asks.
struct IDESwiftDeduplicatedInspectionProvider: DiagnosticProvider {
    let base: SwiftInspectionDiagnosticProvider
    let lint: IDESwiftLintService
    var name: String { base.name }

    func diagnostics(for document: Document) async -> [Diagnostic] {
        await diagnosticsWithFreshness(for: document).diagnostics
    }

    func diagnosticsWithFreshness(for document: Document) async -> (diagnostics: [Diagnostic], staleSources: Set<String>) {
        var result = await base.diagnosticsWithFreshness(for: document)
        guard UserDefaults.standard.bool(forKey: IDESwiftTools.hidesDuplicatesKey), let url = document.url,
              let linted = lint.findings(url: url, text: document.text) else { return result }
        let reported = Set(linted.map { "\($0.range.start.line):\($0.code ?? "")" })
        result.diagnostics.removeAll { diagnostic in
            guard let rule = SwiftInspectionRule.allCases.first(where: { $0.code == diagnostic.code }),
                  let name = rule.swiftLintName else { return false }
            return reported.contains("\(diagnostic.range.start.line):\(name)")
        }
        return result
    }
}
