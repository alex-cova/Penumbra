import Foundation

/// The EditorConfig values Penumbra applies. Unset fields mean the file did not say.
public struct EditorConfigSettings: Equatable, Sendable {
    public var indentStyle: IndentStyle?
    public var indentSize: Int?
    public var endOfLine: LineEnding?
    public var charset: TextFileEncoding?
    public var insertFinalNewline: Bool?
    public var trimTrailingWhitespace: Bool?
    /// `max_line_length`. Nil when no matching section mentioned it. `off` clears a value set by a broader section.
    public var maxLineLength: MaxLineLength?

    public enum MaxLineLength: Equatable, Sendable {
        case characters(Int)
        case off
    }

    public init(
        indentStyle: IndentStyle? = nil,
        indentSize: Int? = nil,
        endOfLine: LineEnding? = nil,
        charset: TextFileEncoding? = nil,
        insertFinalNewline: Bool? = nil,
        trimTrailingWhitespace: Bool? = nil,
        maxLineLength: MaxLineLength? = nil
    ) {
        self.indentStyle = indentStyle
        self.indentSize = indentSize
        self.endOfLine = endOfLine
        self.charset = charset
        self.insertFinalNewline = insertFinalNewline
        self.trimTrailingWhitespace = trimTrailingWhitespace
        self.maxLineLength = maxLineLength
    }

    public enum IndentStyle: Equatable, Sendable {
        case space
        case tab
    }

    public var isEmpty: Bool {
        indentStyle == nil && indentSize == nil && endOfLine == nil && charset == nil
            && insertFinalNewline == nil && trimTrailingWhitespace == nil && maxLineLength == nil
    }
}

/// Reads `.editorconfig` files from `fileURL`'s directory upward until one sets `root = true`.
/// A closer file overrides a farther one, and a later matching section overrides an earlier one.
public enum EditorConfig {
    public static func settings(for fileURL: URL, fileManager: FileManager = .default) -> EditorConfigSettings {
        var resolved = EditorConfigSettings()
        // `deletingLastPathComponent()` on `file:///` yields `file:///../` and then keeps
        // growing, so compare standardized paths and stop at the filesystem root.
        var directory = fileURL.deletingLastPathComponent().standardizedFileURL
        var depth = 0
        while depth < 64 {
            let configURL = directory.appendingPathComponent(".editorconfig")
            if fileManager.fileExists(atPath: configURL.path),
               let text = try? String(contentsOf: configURL, encoding: .utf8) {
                let parsed = parse(text)
                let relative = relativePath(of: fileURL, from: directory)
                if let matched = parsed.settings(matching: relative) {
                    resolved = resolved.fillingEmpty(from: matched)
                }
                if parsed.isRoot { break }
            }
            if directory.path == "/" { break }
            let parent = directory.deletingLastPathComponent().standardizedFileURL
            if parent.path == directory.path { break }
            directory = parent
            depth += 1
        }
        return resolved
    }

    /// `text` with EditorConfig's on-save rules applied. The same edits as
    /// ``saveEdits(_:trimTrailingWhitespace:insertFinalNewline:lineEnding:)``, applied to a copy.
    public static func transformForSave(
        _ text: String,
        trimTrailingWhitespace: Bool,
        insertFinalNewline: Bool,
        lineEnding: LineEnding?
    ) -> String {
        let edits = saveEdits(
            text,
            trimTrailingWhitespace: trimTrailingWhitespace,
            insertFinalNewline: insertFinalNewline,
            lineEnding: lineEnding
        )
        guard !edits.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for edit in edits.reversed() {
            result.replaceCharacters(in: edit.range, with: edit.text)
        }
        return result as String
    }

    /// EditorConfig's on-save rules as replacements of `text`: UTF-16 ranges of `text` as it is,
    /// ascending and not overlapping. Trailing spaces and tabs are dropped from each line, line
    /// breaks that differ from `lineEnding` are rewritten, and a missing final line break is added
    /// when the text would not otherwise be empty. Empty when nothing changes.
    ///
    /// A save applies these to the editor's buffer before writing, so the file and the buffer stay
    /// the same text (and the user can undo them).
    public static func saveEdits(
        _ text: String,
        trimTrailingWhitespace: Bool,
        insertFinalNewline: Bool,
        lineEnding: LineEnding?
    ) -> [(range: NSRange, text: String)] {
        guard trimTrailingWhitespace || insertFinalNewline || lineEnding != nil else { return [] }
        let units = Array(text.utf16)
        let count = units.count
        let ending = lineEnding?.symbol
        let endingUnits = ending.map { Array($0.utf16) }
        var edits: [(range: NSRange, text: String)] = []
        var lineStart = 0
        var lastLineHasContent = false
        while true {
            var breakStart = lineStart
            while breakStart < count, units[breakStart] != 0x0A, units[breakStart] != 0x0D {
                breakStart += 1
            }
            var trimStart = breakStart
            if trimTrailingWhitespace {
                while trimStart > lineStart, units[trimStart - 1] == 0x20 || units[trimStart - 1] == 0x09 {
                    trimStart -= 1
                }
            }
            guard breakStart < count else {
                if trimStart < breakStart {
                    edits.append((NSRange(location: trimStart, length: breakStart - trimStart), ""))
                }
                lastLineHasContent = trimStart > lineStart
                break
            }
            let breakLength = units[breakStart] == 0x0D && breakStart + 1 < count && units[breakStart + 1] == 0x0A ? 2 : 1
            let breakEnd = breakStart + breakLength
            if let ending, let endingUnits, !units[breakStart ..< breakEnd].elementsEqual(endingUnits) {
                edits.append((NSRange(location: trimStart, length: breakEnd - trimStart), ending))
            } else if trimStart < breakStart {
                edits.append((NSRange(location: trimStart, length: breakStart - trimStart), ""))
            }
            lineStart = breakEnd
        }
        if insertFinalNewline, lastLineHasContent {
            let newline = ending ?? "\n"
            if let last = edits.last, last.range.upperBound == count {
                edits[edits.count - 1].text += newline
            } else {
                edits.append((NSRange(location: count, length: 0), newline))
            }
        }
        return edits
    }

    private static func relativePath(of fileURL: URL, from directory: URL) -> String {
        let base = directory.standardizedFileURL.path
        let full = fileURL.standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        if full.hasPrefix(prefix) {
            return String(full.dropFirst(prefix.count))
        }
        return fileURL.lastPathComponent
    }
}

private struct ParsedEditorConfig {
    var isRoot = false
    var sections: [(pattern: String, settings: EditorConfigSettings)] = []

    func settings(matching relativePath: String) -> EditorConfigSettings? {
        var matched = EditorConfigSettings()
        var any = false
        for section in sections where EditorConfigGlob.matches(pattern: section.pattern, path: relativePath) {
            matched = matched.overlaying(section.settings)
            any = true
        }
        return any ? matched : nil
    }
}

private func parse(_ text: String) -> ParsedEditorConfig {
    var parsed = ParsedEditorConfig()
    var currentPattern: String?
    var current = EditorConfigSettings()
    func flush() {
        if let currentPattern {
            parsed.sections.append((currentPattern, current))
        }
        current = EditorConfigSettings()
    }
    for rawLine in text.split(whereSeparator: \.isNewline) {
        let line = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let stripped = line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if stripped.isEmpty { continue }
        if stripped.hasPrefix("["), stripped.hasSuffix("]") {
            flush()
            currentPattern = String(stripped.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            continue
        }
        let parts = stripped.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { continue }
        let key = parts[0].lowercased()
        let value = parts[1].lowercased()
        if currentPattern == nil {
            if key == "root" { parsed.isRoot = value == "true" }
            continue
        }
        switch key {
        case "indent_style":
            if value == "space" { current.indentStyle = .space }
            else if value == "tab" { current.indentStyle = .tab }
        case "indent_size", "tab_width":
            if let size = Int(value), size > 0 { current.indentSize = size }
        case "end_of_line":
            switch value {
            case "lf": current.endOfLine = .lf
            case "crlf": current.endOfLine = .crlf
            case "cr": current.endOfLine = .cr
            default: break
            }
        case "charset":
            current.charset = editorConfigCharset(value)
        case "insert_final_newline":
            if value == "true" || value == "false" { current.insertFinalNewline = value == "true" }
        case "trim_trailing_whitespace":
            if value == "true" || value == "false" { current.trimTrailingWhitespace = value == "true" }
        case "max_line_length":
            if value == "off" {
                current.maxLineLength = .off
            } else if let length = Int(value), length > 0 {
                current.maxLineLength = .characters(length)
            }
        default:
            break
        }
    }
    flush()
    return parsed
}

private func editorConfigCharset(_ value: String) -> TextFileEncoding? {
    switch value {
    case "utf-8": TextFileEncoding.utf8
    case "utf-8-bom": TextFileEncoding.utf8WithBOM
    case "utf-16le": TextFileEncoding.utf16LE
    case "utf-16be": TextFileEncoding.utf16BE
    case "latin1": TextFileEncoding.all.first { $0.id == "latin1" }
    default: nil
    }
}

private enum EditorConfigGlob {
    static func matches(pattern: String, path: String) -> Bool {
        if pattern == "*" { return true }
        // A pattern with no slash matches the file name, so `*.java` covers `src/Foo.java`.
        let target = pattern.contains("/") ? path : (path as NSString).lastPathComponent
        let regex = "^" + regexBody(pattern) + "$"
        return target.range(of: regex, options: .regularExpression) != nil
    }

    private static func regexBody(_ pattern: String) -> String {
        var result = ""
        var index = pattern.startIndex
        while index < pattern.endIndex {
            let character = pattern[index]
            if character == "*" {
                let next = pattern.index(after: index)
                if next < pattern.endIndex, pattern[next] == "*" {
                    result += ".*"
                    index = pattern.index(after: next)
                    if index < pattern.endIndex, pattern[index] == "/" {
                        index = pattern.index(after: index)
                    }
                } else {
                    result += "[^/]*"
                    index = next
                }
            } else if character == "?" {
                result += "[^/]"
                index = pattern.index(after: index)
            } else if character == "{" {
                if let end = pattern[index...].firstIndex(of: "}") {
                    let body = pattern[pattern.index(after: index)..<end]
                    let options = body.split(separator: ",").map { regexBody(String($0)) }
                    result += "(?:" + options.joined(separator: "|") + ")"
                    index = pattern.index(after: end)
                } else {
                    result += "\\{"
                    index = pattern.index(after: index)
                }
            } else if "\\^$.|+()[]".contains(character) {
                result += "\\" + String(character)
                index = pattern.index(after: index)
            } else {
                result.append(character)
                index = pattern.index(after: index)
            }
        }
        return result
    }
}

private extension EditorConfigSettings {
    func overlaying(_ other: EditorConfigSettings) -> EditorConfigSettings {
        EditorConfigSettings(
            indentStyle: other.indentStyle ?? indentStyle,
            indentSize: other.indentSize ?? indentSize,
            endOfLine: other.endOfLine ?? endOfLine,
            charset: other.charset ?? charset,
            insertFinalNewline: other.insertFinalNewline ?? insertFinalNewline,
            trimTrailingWhitespace: other.trimTrailingWhitespace ?? trimTrailingWhitespace,
            maxLineLength: other.maxLineLength ?? maxLineLength
        )
    }

    /// Keeps values already set and takes the rest from `other` (a more distant config file).
    func fillingEmpty(from other: EditorConfigSettings) -> EditorConfigSettings {
        EditorConfigSettings(
            indentStyle: indentStyle ?? other.indentStyle,
            indentSize: indentSize ?? other.indentSize,
            endOfLine: endOfLine ?? other.endOfLine,
            charset: charset ?? other.charset,
            insertFinalNewline: insertFinalNewline ?? other.insertFinalNewline,
            trimTrailingWhitespace: trimTrailingWhitespace ?? other.trimTrailingWhitespace,
            maxLineLength: maxLineLength ?? other.maxLineLength
        )
    }
}
