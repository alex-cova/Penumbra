import EditorIntelligence
import Foundation
import SwiftIntelligence

/// Reformat Code and reformat on save for Swift: swift-format when Settings ▸ Swift chooses it (or
/// the project has a `.swift-format`), else the built-in formatter, which also takes over when
/// swift-format fails.
struct IDESwiftExternalFormattingProvider: FormattingProviding {
    let builtIn: SwiftFormattingProvider
    /// The trusted project folder holding a file, or nil, in which case no tool runs.
    let trustedRoot: @Sendable (URL) async -> URL?
    /// Why swift-format was not used although it should have been.
    let onFailure: @Sendable (String) async -> Void
    /// The preferences suite; nil is the app's own.
    var defaultsSuite: String?

    private var defaults: UserDefaults { defaultsSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard }

    func supportsFormatting(_ document: Document) -> Bool { builtIn.supportsFormatting(document) }

    func formatDocument(_ document: Document) async -> [TextEdit] {
        if let edits = await swiftFormat(document, range: nil) { return edits }
        return await builtIn.formatDocument(document)
    }

    func formatSelection(in document: Document, range: EditorIntelligence.TextRange) async -> [TextEdit] {
        if let edits = await swiftFormat(document, range: range) { return edits }
        return await builtIn.formatSelection(in: document, range: range)
    }

    /// Nil when the built-in formatter should do it.
    private func swiftFormat(_ document: Document, range: EditorIntelligence.TextRange?) async -> [TextEdit]? {
        let choice = IDESwiftTools.formatterChoice(defaults)
        guard choice != .builtIn, document.languageIdentifier == "swift", let url = document.url,
              let root = await trustedRoot(url),
              choice == .swiftFormat
                || IDESwiftTools.configuration(named: IDESwiftTools.formatConfigName, for: url, root: root) != nil
        else { return nil }
        guard let tool = await IDESwiftTools.swiftFormat(defaults: defaults) else {
            await onFailure("swift-format was not found.")
            return nil
        }
        let text = Self.text(of: document)
        var arguments = ["format", "--assume-filename", url.path]
        if let range {
            let ns = text as NSString
            let start = min(max(0, range.start.utf16Offset), ns.length)
            let end = min(max(start, range.end.utf16Offset), ns.length)
            func line(at offset: Int) -> Int {
                ns.substring(to: offset).utf16.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
            }
            let first = line(at: start)
            // A selection that ends at the start of a line does not include that line.
            let last = max(first, line(at: end > start ? end - 1 : end))
            arguments += ["--lines", "\(first):\(last)"]
        }
        arguments.append("-")
        guard let output = await IDESwiftTools.run(tool, arguments, input: text, directory: url.deletingLastPathComponent())
        else {
            await onFailure("swift-format did not answer.")
            return nil
        }
        guard output.succeeded, !(output.stdout.isEmpty && !text.isEmpty) else {
            await onFailure(output.stderr.split(separator: "\n").first.map(String.init) ?? "swift-format failed.")
            return nil
        }
        return SwiftFormattingProvider.edits(from: text, to: output.stdout)
    }

    private static func text(of document: Document) -> String {
        if let text = document.contentSnapshot.text { return text }
        let length = document.contentSnapshot.utf16Length
        return length > 0 ? document.substring(utf16Offset: 0, length: length) : ""
    }
}
