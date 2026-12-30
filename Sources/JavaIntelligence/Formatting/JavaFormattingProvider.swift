import EditorIntelligence
import Foundation

/// Reformats Java with the built-in ``JavaFormatter``. A file that does not parse cleanly is left
/// alone, so it never mangles code that is mid-edit.
public actor JavaFormattingProvider: FormattingProviding {
    private var options = JavaFormattingOptions()
    private var indentUnitProvider: (@Sendable () async -> String)?
    private var styleProvider: (@Sendable (URL?) async -> FormattingStyle)?
    private var importIndex: JavaIndex?

    public init() {}

    /// The indentation unit to lay code out with (`"    "`, `"\t"`), from the editor's settings.
    public func setIndentUnit(_ unit: String) {
        options.indentUnit = unit.isEmpty ? "    " : unit
    }

    /// Asks for the indentation unit each time code is formatted, so a change to the editor's tab
    /// settings applies to the next reformat without any other wiring.
    public func setIndentUnitProvider(_ provider: (@Sendable () async -> String)?) {
        indentUnitProvider = provider
    }

    /// Asks for the whole style of a file each time it is formatted: its indentation, the margin to wrap at, and
    /// whether imports are optimized too. The host reads EditorConfig and its settings for the file's URL, so a
    /// project's `indent_size` and `max_line_length` apply. It takes the place of the indent unit provider.
    public func setStyleProvider(_ provider: (@Sendable (URL?) async -> FormattingStyle)?) {
        styleProvider = provider
    }

    private func currentOptions(for url: URL?) async -> (options: JavaFormattingOptions, optimizesImports: Bool) {
        // A copy, so clearing the provider returns to the unit set with `setIndentUnit` (or the
        // default) instead of keeping whatever the host answered last.
        var current = options
        var optimizesImports = false
        if let styleProvider {
            let style = await styleProvider(url)
            current.indentUnit = style.indentUnit.isEmpty ? "    " : style.indentUnit
            if let column = style.wrapColumn {
                current.wrapping = JavaWrapOptions(
                    rightMargin: column, tabWidth: style.tabWidth, style: style.chopsDownLists ? .chopDownIfLong : .wrapIfLong
                )
            }
            optimizesImports = style.optimizesImports
        } else if let indentUnitProvider {
            let unit = await indentUnitProvider()
            current.indentUnit = unit.isEmpty ? "    " : unit
        }
        return (current, optimizesImports)
    }

    /// The index that says which packages may become `p.*` when formatting optimizes imports.
    public func setImportIndex(_ index: JavaIndex?) {
        importIndex = index
    }

    /// Without an index nothing can be shown safe to collapse, so every single import stays.
    private func unsafeStarContainers(_ source: String) async -> Set<String> {
        if let importIndex {
            return await JavaImportConflicts.unsafeStarContainers(in: source, index: importIndex)
        }
        guard let tree = JavaSyntaxParser().parse(source) else {
            return []
        }
        return Set(JavaImportList(tree: tree).entries.map { JavaImportOrganizer.importContainer($0.qualifiedName) })
    }

    public nonisolated func supportsFormatting(_ document: Document) -> Bool {
        document.languageIdentifier == "java"
    }

    public func formatDocument(_ document: Document) async -> [TextEdit] {
        guard document.languageIdentifier == "java" else { return [] }
        let text = JavaNavigationText.fullText(of: document)
        let (current, optimizesImports) = await currentOptions(for: document.url)
        guard var formatted = JavaFormatter.format(text, options: current) else { return [] }
        if optimizesImports {
            let edits = JavaImportOrganizer.edits(in: formatted, unsafeStarContainers: await unsafeStarContainers(formatted))
            if let organized = try? WorkspaceEdit.apply(edits, to: formatted) { formatted = organized }
        }
        return MinimalTextEdits.edits(from: text, to: formatted)
    }

    public func formatSelection(in document: Document, range: EditorIntelligence.TextRange) async -> [TextEdit] {
        guard document.languageIdentifier == "java" else { return [] }
        let text = JavaNavigationText.fullText(of: document)
        // The layout keeps every line break, so line numbers are stable and only the selected lines change; those
        // lines are then wrapped, which is the one thing that can change how many lines there are.
        let (rangeOptions, _) = await currentOptions(for: document.url)
        let ns = text as NSString
        let start = min(max(0, range.start.utf16Offset), ns.length)
        let end = min(max(start, range.end.utf16Offset), ns.length)
        func line(at offset: Int) -> Int {
            ns.substring(to: offset).utf16.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        }
        let first = line(at: start)
        var last = line(at: end)
        // A selection that ends at the start of a line does not include that line.
        if end > start, end <= ns.length, ns.character(at: end - 1) == 0x0A { last = max(first, last - 1) }
        guard let formatted = JavaFormatter.formatLines(text, lines: first...last, options: rangeOptions) else { return [] }
        let newLines = formatted.text.components(separatedBy: "\n")
        guard formatted.outputLines.upperBound <= newLines.count else { return [] }
        return MinimalTextEdits.edits(replacingLines: first...last, of: text, with: Array(newLines[formatted.outputLines]))
    }
}
