import EditorIntelligence
import Foundation

/// Structural search and replace over Java sources: a pattern (Java with `$name$` placeholders) is matched against
/// the syntax trees of files, so formatting and comments do not matter and `a.equals(b)` is found whatever `a` and
/// `b` are. See ``JavaStructuralQuery`` for what a variable can be told, and ``JavaStructuralMatcher`` for the
/// rules of matching.
///
/// What it is not: it knows no types, so a variable cannot be limited to expressions of a type, and a replacement
/// adds no imports and does not parenthesize.
public enum JavaStructuralSearch {
    public struct Result: Sendable {
        public var matches: [JavaStructuralMatch]
        public var filesSearched: Int
        /// The search stopped at its limit; there are more matches.
        public var isTruncated: Bool
    }

    // MARK: - Analysis

    /// How the pattern reads and which variables it has, or why it is not usable.
    public static func analyze(_ pattern: String) throws -> JavaStructuralPatternInfo {
        let parsed = try JavaStructuralParsedPattern.parse(pattern)
        return JavaStructuralPatternInfo(variables: parsed.variables, kind: parsed.context.title)
    }

    // MARK: - Search

    /// The matches in one file's text.
    public static func matches(of query: JavaStructuralQuery, in source: String, url: URL) throws -> [JavaStructuralMatch] {
        let matcher = try JavaStructuralMatcher(query: query)
        return matches(matcher: matcher, source: source, url: url)
    }

    private static func matches(matcher: JavaStructuralMatcher, source: String, url: URL) -> [JavaStructuralMatch] {
        guard let tree = JavaSyntaxParser().parse(source) else { return [] }
        return matcher.matches(in: tree).map { raw in
            let range = raw.byteRange
            let text = JavaNavigationText.textRange(for: range, in: source)
            let ns = source as NSString
            let location = text.start.utf16Offset
            let line = ns.lineRange(for: NSRange(location: min(location, ns.length), length: 0))
            return JavaStructuralMatch(
                url: url, byteRange: range,
                utf16Range: NSRange(location: location, length: text.end.utf16Offset - location),
                matchedText: String(decoding: Array(source.utf8)[range], as: UTF8.self),
                line: text.start.line, column: text.start.column,
                lineText: ns.substring(with: line).trimmingCharacters(in: .newlines),
                bindings: raw.bindings.values.mapValues(\.text)
            )
        }
    }

    /// Searches `files`. `textProvider` supplies unsaved buffers; a file it does not know is read from disk.
    public static func search(
        _ query: JavaStructuralQuery, in files: [URL], textProvider: (@Sendable (URL) async -> String?)? = nil, limit: Int = 5000
    ) async throws -> Result {
        // Fail on a bad pattern once, before any file is read.
        let probe = try JavaStructuralMatcher(query: query)
        let required = requiredIdentifiers(of: probe.pattern)
        var result = Result(matches: [], filesSearched: 0, isTruncated: false)
        let width = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))
        var iterator = files.makeIterator()

        try await withThrowingTaskGroup(of: (Int, [JavaStructuralMatch]).self) { group in
            func addNext() -> Bool {
                guard let url = iterator.next() else { return false }
                group.addTask {
                    guard !Task.isCancelled else { return (0, []) }
                    var text: String?
                    if let textProvider { text = await textProvider(url) }
                    if text == nil { text = try? String(contentsOf: url, encoding: .utf8) }
                    guard let text else { return (0, []) }
                    guard required.allSatisfy({ text.contains($0) }) else { return (1, []) }
                    let matcher = try JavaStructuralMatcher(query: query)
                    return (1, matches(matcher: matcher, source: text, url: url))
                }
                return true
            }
            for _ in 0..<width where !addNext() { break }
            while let (searched, found) = try await group.next() {
                result.filesSearched += searched
                result.matches += found
                if result.matches.count >= limit {
                    result.isTruncated = true
                    group.cancelAll()
                    continue
                }
                if !Task.isCancelled { _ = addNext() }
            }
        }
        result.matches.sort {
            $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.byteRange.lowerBound < $1.byteRange.lowerBound
        }
        if result.matches.count > limit { result.matches = Array(result.matches.prefix(limit)) }
        return result
    }

    /// The identifiers the pattern spells out: a file that lacks one cannot match, so it is not even parsed.
    private static func requiredIdentifiers(of pattern: JavaStructuralParsedPattern) -> [String] {
        var names = Set<String>()
        var stack = pattern.items
        while let node = stack.popLast() {
            if (node.type == "identifier" || node.type == "type_identifier"), JavaStructuralParsedPattern.placeholderName(node) == nil,
               node.namedChildCount == 0 {
                names.insert(node.text)
            }
            stack.append(contentsOf: node.namedChildren)
        }
        return names.sorted { $0.count > $1.count }
    }

    /// Every `.java` file under `roots` (a file root counts as itself), sorted.
    public static func javaFiles(under roots: [URL]) -> [URL] {
        files(withExtension: "java", under: roots)
    }

    /// Every file with `fileExtension` under `roots`, sorted; the dialog's other languages use it too.
    public static func files(withExtension fileExtension: String, under roots: [URL]) -> [URL] {
        var files: [URL] = []
        for root in roots {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else { continue }
            if !isDirectory.boolValue {
                if root.pathExtension == fileExtension { files.append(root.standardizedFileURL) }
                continue
            }
            guard let walker = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in walker where url.pathExtension == fileExtension && !ExcludedSourceFolders.shared.contains(url.path) {
                files.append(url.standardizedFileURL)
            }
        }
        return Array(Set(files)).sorted { $0.path < $1.path }
    }

    // MARK: - Replace

    /// Checks the replacement the way the pattern is checked: it must read as the same kind of code, and use only
    /// variables the pattern has.
    public static func validateReplacement(of query: JavaStructuralQuery) throws {
        guard let replacement = query.replacement else { return }
        let pattern = try JavaStructuralParsedPattern.parse(query.pattern)
        let parsed: JavaStructuralParsedPattern
        do {
            parsed = try JavaStructuralParsedPattern.parse(replacement)
        } catch {
            throw JavaStructuralError.invalidReplacement("The replacement is not valid Java: \(error.localizedDescription)")
        }
        guard parsed.context == pattern.context else {
            throw JavaStructuralError.invalidReplacement(
                "The pattern is \(pattern.context.title) but the replacement reads as \(parsed.context.title)."
            )
        }
        let unknown = parsed.variables.filter { !pattern.variables.contains($0) }
        if !unknown.isEmpty {
            throw JavaStructuralError.invalidReplacement("\(unknown.map { "$\($0)$" }.joined(separator: ", ")) is not in the pattern.")
        }
        if pattern.context == .members, pattern.items.count > 1 {
            throw JavaStructuralError.unsupportedReplacement("Replacing needs a pattern with one declaration.")
        }
    }

    /// The edit that writes the replacement over each match. Matches inside another match are left to the outer
    /// one, and a file that changed since the search is skipped with a warning.
    public static func replacementPlan(
        for matches: [JavaStructuralMatch], query: JavaStructuralQuery, textProvider: (@Sendable (URL) async -> String?)? = nil
    ) async throws -> WorkspaceEditPlan {
        guard let template = query.replacement else { throw JavaStructuralError.invalidReplacement("Enter a replacement.") }
        try validateReplacement(of: query)
        var plan = WorkspaceEditPlan(title: "Structural Replace")
        let byFile = Dictionary(grouping: matches, by: { $0.url.standardizedFileURL })
        for url in byFile.keys.sorted(by: { $0.path < $1.path }) {
            var text: String?
            if let textProvider { text = await textProvider(url) }
            if text == nil { text = try? String(contentsOf: url, encoding: .utf8) }
            guard let source = text else {
                plan.warnings.append("\(url.lastPathComponent) could not be read.")
                continue
            }
            let bytes = Array(source.utf8)
            var lastEnd = -1
            var skipped = 0
            let ordered = (byFile[url] ?? []).sorted {
                $0.byteRange.lowerBound != $1.byteRange.lowerBound
                    ? $0.byteRange.lowerBound < $1.byteRange.lowerBound : $0.byteRange.upperBound > $1.byteRange.upperBound
            }
            for match in ordered {
                guard match.byteRange.lowerBound >= lastEnd else { continue }
                guard match.byteRange.upperBound <= bytes.count,
                      String(decoding: bytes[match.byteRange], as: UTF8.self) == match.matchedText else {
                    skipped += 1
                    continue
                }
                let indent = leadingIndent(of: bytes, at: match.byteRange.lowerBound)
                var newText = try expand(template, bindings: match.bindings)
                if newText.contains("\n") { newText = newText.replacingOccurrences(of: "\n", with: "\n" + indent) }
                lastEnd = match.byteRange.upperBound
                guard newText != match.matchedText else { continue }
                plan.entries.append(JavaRefactoringText.planEntry(
                    url: url, byteRange: match.byteRange, oldText: match.matchedText, newText: newText, source: source,
                    description: "structural replace"
                ))
            }
            if skipped > 0 {
                plan.warnings.append("\(url.lastPathComponent): \(skipped) match\(skipped == 1 ? "" : "es") changed since the search and \(skipped == 1 ? "was" : "were") skipped.")
            }
        }
        return plan
    }

    /// `template` with each `$name$` replaced by the code the variable bound to.
    static func expand(_ template: String, bindings: [String: String]) throws -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\$([A-Za-z_][A-Za-z0-9_]*)\$"#) else { return template }
        let ns = template as NSString
        var out = ""
        var cursor = 0
        for match in regex.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let name = ns.substring(with: match.range(at: 1))
            guard let bound = bindings[name] else {
                throw JavaStructuralError.invalidReplacement("$\(name)$ is not bound by the pattern.")
            }
            out += bound
            cursor = match.range.location + match.range.length
        }
        return out + ns.substring(from: cursor)
    }

    private static func leadingIndent(of bytes: [UInt8], at offset: Int) -> String {
        var start = offset
        while start > 0, bytes[start - 1] != 10 { start -= 1 }
        var end = start
        while end < bytes.count, bytes[end] == 32 || bytes[end] == 9 { end += 1 }
        return String(decoding: bytes[start..<min(end, offset)], as: UTF8.self)
    }
}
