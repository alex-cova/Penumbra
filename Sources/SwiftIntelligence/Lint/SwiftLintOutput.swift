import EditorIntelligence
import Foundation

/// `swiftlint lint --reporter json` turned into diagnostics. Pure: the host runs the tool.
public enum SwiftLintOutput {
    public static let diagnosticSource = "swiftlint"

    private struct Violation: Decodable {
        var line: Int?
        var character: Int?
        var reason: String
        var rule_id: String
        var severity: String
    }

    /// Nil when `output` is not SwiftLint's JSON, so a failed run is not read as a clean file.
    /// `text` is the text that was linted; SwiftLint counts lines and characters from one.
    public static func diagnostics(from output: Data, text: String) -> [Diagnostic]? {
        guard let violations = try? JSONDecoder().decode([Violation].self, from: output) else { return nil }
        let map = SourceTextMap(text)
        var lines: [(start: Int, contents: Substring)] = []
        var offset = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            lines.append((offset, line))
            offset += line.utf16.count + 1
        }
        return violations.map { violation in
            let index = min(max(0, (violation.line ?? 1) - 1), lines.count - 1)
            let line = lines[index]
            let scalars = line.contents.unicodeScalars
            let column: Int
            if let character = violation.character {
                column = scalars.prefix(max(0, character - 1)).reduce(0) { $0 + $1.utf16.count }
            } else {
                column = line.contents.prefix { $0 == " " || $0 == "\t" }.utf16.count
            }
            // The word at the column, else one character; a finding on a whole line marks all of it.
            let rest = Substring(decoding: Array(line.contents.utf16.dropFirst(column)), as: UTF16.self)
            let word = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" }.utf16.count
            let length = violation.character == nil ? rest.utf16.count : max(word, min(1, rest.utf16.count))
            let start = line.start + column
            return Diagnostic(
                severity: violation.severity.lowercased() == "error" ? .error : .warning,
                message: violation.reason,
                range: EditorIntelligence.TextRange(
                    start: map.position(utf16: start), end: map.position(utf16: start + length)),
                source: diagnosticSource,
                code: violation.rule_id
            )
        }
    }

    /// `swiftlint --fix --use-stdin` prints the corrected text and then one newline of its own.
    public static func fixedText(from output: String) -> String {
        output.hasSuffix("\n") ? String(output.dropLast()) : output
    }
}
