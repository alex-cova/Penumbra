import EditorIntelligence
import Foundation

/// A build file as the user sees it (the open buffer, else the file on disk).
struct IDEDependencyBuildFile: Sendable, Equatable {
    let url: URL
    let text: String
}

/// One change to a build file: where the old version is, and what replaces it.
struct IDEDependencyVersionEdit: Equatable, Sendable {
    let file: URL
    /// UTF-16, in the text the edit was computed from.
    let range: NSRange
    let replacement: String
    /// Where the version was: `pom.xml`, `property log4j.version in pom.xml`.
    let summary: String
}

/// Finds where a library's version is written in the project's build files and says what to replace.
/// It changes only a version it can read back as exactly the one being left, in one of these forms:
///
/// - Maven: `<version>` of the `<dependency>`, or the `<properties>` entry it names with `${…}`.
/// - Gradle: `"group:artifact:version"`, the same with a `$name` / `${name}` variable defined in the file
///   (`val`, `def`, `ext`, `by extra`) or in `gradle.properties`, and `group = …, name = …, version = …`.
/// - A version catalog: `"group:artifact:version"`, or `module = "group:artifact"` (or `group` and `name`)
///   with `version = "…"` or `version.ref = "…"` pointing at `[versions]`.
///
/// A library with no version of its own in these files (one a BOM or the parent POM manages, one that
/// only arrives through another library) gives no edits: the panel then only offers to copy the version.
enum IDEDependencyVersionEditor {
    static func edits(
        group: String, artifact: String, from: String, to: String, in files: [IDEDependencyBuildFile]
    ) -> [IDEDependencyVersionEdit] {
        guard !group.isEmpty, !artifact.isEmpty, !from.isEmpty, from != to else { return [] }
        let pattern = Pattern(group: group, artifact: artifact, from: from)
        var edits: [IDEDependencyVersionEdit] = []
        let poms = files.filter { $0.url.lastPathComponent == "pom.xml" }
        let properties = files.filter { $0.url.lastPathComponent == "gradle.properties" }
        for file in files {
            let name = file.url.lastPathComponent
            if name == "pom.xml" {
                edits += mavenEdits(file, pattern: pattern, to: to, poms: poms)
            } else if name.hasSuffix(".gradle") || name.hasSuffix(".gradle.kts") {
                edits += gradleEdits(file, pattern: pattern, to: to, properties: properties)
            } else if name.hasSuffix(".versions.toml") {
                edits += catalogEdits(file, pattern: pattern, to: to)
            }
        }
        var seen = Set<String>()
        return edits.filter { seen.insert("\($0.file.path):\($0.range.location):\($0.range.length)").inserted }
    }

    /// The pieces every search is built from, already escaped for a regular expression.
    private struct Pattern {
        let group: String
        let artifact: String
        let from: String
        var coordinates: String { esc(group) + ":" + esc(artifact) }
        var version: String { esc(from) }
        func esc(_ text: String) -> String { NSRegularExpression.escapedPattern(for: text) }
    }

    // MARK: - Maven

    private static func mavenEdits(
        _ file: IDEDependencyBuildFile, pattern: Pattern, to: String, poms: [IDEDependencyBuildFile]
    ) -> [IDEDependencyVersionEdit] {
        var edits: [IDEDependencyVersionEdit] = []
        let text = file.text as NSString
        for block in matches("<dependency>(.*?)</dependency>", in: file.text, options: [.dotMatchesLineSeparators]) {
            let body = text.substring(with: block.range(at: 1))
            guard tag("groupId", in: body) == pattern.group, tag("artifactId", in: body) == pattern.artifact,
                  let version = firstMatch("<version>\\s*([^<]*?)\\s*</version>", in: body) else { continue }
            let value = (body as NSString).substring(with: version.range(at: 1))
            let absolute = NSRange(location: block.range(at: 1).location + version.range(at: 1).location, length: version.range(at: 1).length)
            if value == pattern.from {
                edits.append(.init(file: file.url, range: absolute, replacement: to, summary: "\(file.url.lastPathComponent): <version>"))
            } else if let name = firstMatch("^\\$\\{([^}]+)\\}$", in: value).map({ (value as NSString).substring(with: $0.range(at: 1)) }) {
                // The version is a property; it is defined in this POM or one of the project's others.
                let definition = "<\(pattern.esc(name))>\\s*(\(pattern.version))\\s*</\(pattern.esc(name))>"
                for pom in poms {
                    for found in matches(definition, in: pom.text) {
                        edits.append(.init(
                            file: pom.url, range: found.range(at: 1), replacement: to,
                            summary: "property \(name) in \(pom.url.lastPathComponent)"
                        ))
                    }
                }
            }
        }
        return edits
    }

    private static func tag(_ name: String, in body: String) -> String? {
        guard let found = firstMatch("<\(name)>\\s*([^<]*?)\\s*</\(name)>", in: body) else { return nil }
        return (body as NSString).substring(with: found.range(at: 1))
    }

    // MARK: - Gradle

    private static func gradleEdits(
        _ file: IDEDependencyBuildFile, pattern: Pattern, to: String, properties: [IDEDependencyBuildFile]
    ) -> [IDEDependencyVersionEdit] {
        let label = file.url.lastPathComponent
        var edits = literalEdits(file, pattern: pattern, to: to)

        // "group:artifact:$name" and "group:artifact:${name}".
        let variable = "([\"'])\(pattern.coordinates):\\$\\{?([A-Za-z_]\\w*)\\}?(?=(?::[^\"']*)?\\1)"
        let names = Set(matches(variable, in: file.text).map { (file.text as NSString).substring(with: $0.range(at: 2)) })
        for name in names.sorted() {
            let escaped = pattern.esc(name)
            let definitions = [
                "(?m)^[ \\t]*(?:(?:val|var|def|final)[ \\t]+)?(?:(?:project\\.)?ext\\.)?\(escaped)[ \\t]*=[ \\t]*([\"'])(\(pattern.version))\\1",
                "(?m)^[ \\t]*(?:val|var)[ \\t]+\(escaped)[ \\t]+by[ \\t]+extra\\([ \\t]*([\"'])(\(pattern.version))\\1"
            ]
            for definition in definitions {
                for found in matches(definition, in: file.text) {
                    edits.append(.init(file: file.url, range: found.range(at: 2), replacement: to, summary: "\(name) in \(label)"))
                }
            }
            let property = "(?m)^[ \\t]*\(escaped)[ \\t]*[=:][ \\t]*(\(pattern.version))[ \\t]*$"
            for propertiesFile in properties {
                for found in matches(property, in: propertiesFile.text) {
                    edits.append(.init(file: propertiesFile.url, range: found.range(at: 1), replacement: to, summary: "\(name) in gradle.properties"))
                }
            }
        }

        // group = "…", name = "…", version = "…" (Groovy also writes the key with a colon).
        let map = "group[ \\t]*[=:][ \\t]*([\"'])\(pattern.esc(pattern.group))\\1[ \\t]*,\\s*name[ \\t]*[=:][ \\t]*([\"'])\(pattern.esc(pattern.artifact))\\2[ \\t]*,\\s*version[ \\t]*[=:][ \\t]*([\"'])(\(pattern.version))\\3"
        for found in matches(map, in: file.text) {
            edits.append(.init(file: file.url, range: found.range(at: 4), replacement: to, summary: label))
        }
        return edits
    }

    /// `"group:artifact:version"`, with an optional `:classifier` or `@extension` after it.
    private static func literalEdits(_ file: IDEDependencyBuildFile, pattern: Pattern, to: String) -> [IDEDependencyVersionEdit] {
        let literal = "([\"'])\(pattern.coordinates):(\(pattern.version))(?=(?::[^\"']*)?(?:@\\w+)?\\1)"
        return matches(literal, in: file.text).map {
            .init(file: file.url, range: $0.range(at: 2), replacement: to, summary: file.url.lastPathComponent)
        }
    }

    // MARK: - Version catalog

    private static func catalogEdits(
        _ file: IDEDependencyBuildFile, pattern: Pattern, to: String
    ) -> [IDEDependencyVersionEdit] {
        let label = file.url.lastPathComponent
        var edits = literalEdits(file, pattern: pattern, to: to)
        let text = file.text as NSString
        // An inline table, with one level of braces inside it (`version = { ref = "x" }`).
        let table = "\\{[^{}]*(?:\\{[^{}]*\\}[^{}]*)*\\}"
        for block in matches(table, in: file.text) {
            let body = text.substring(with: block.range)
            let named = firstMatch("module[ \\t]*=[ \\t]*\"\(pattern.coordinates)\"", in: body) != nil
                || (firstMatch("group[ \\t]*=[ \\t]*\"\(pattern.esc(pattern.group))\"", in: body) != nil
                    && firstMatch("name[ \\t]*=[ \\t]*\"\(pattern.esc(pattern.artifact))\"", in: body) != nil)
            guard named else { continue }
            if let literal = firstMatch("version[ \\t]*=[ \\t]*\"(\(pattern.version))\"", in: body) {
                edits.append(.init(
                    file: file.url, range: NSRange(location: block.range.location + literal.range(at: 1).location, length: literal.range(at: 1).length),
                    replacement: to, summary: label
                ))
            } else if let reference = firstMatch("version(?:\\.ref|[ \\t]*=[ \\t]*\\{[ \\t]*ref)[ \\t]*=[ \\t]*\"([^\"]+)\"", in: body) {
                let key = (body as NSString).substring(with: reference.range(at: 1))
                let definition = "(?m)^[ \\t]*\(pattern.esc(key))[ \\t]*=[ \\t]*\"(\(pattern.version))\""
                for found in matches(definition, in: file.text) {
                    edits.append(.init(file: file.url, range: found.range(at: 1), replacement: to, summary: "\(key) in \(label)"))
                }
            }
        }
        return edits
    }

    // MARK: - Applying

    /// The edits as a workspace edit, so open buffers change as one undo step and closed files are written.
    static func workspaceEdit(from edits: [IDEDependencyVersionEdit], texts: [URL: String], title: String) -> WorkspaceEdit {
        var changes: [URL: [TextEdit]] = [:]
        for edit in edits {
            guard let text = texts[edit.file] else { continue }
            changes[edit.file, default: []].append(TextEdit(range: textRange(edit.range, in: text), replacement: edit.replacement))
        }
        return WorkspaceEdit(changes: changes, title: title)
    }

    static func textRange(_ range: NSRange, in text: String) -> EditorIntelligence.TextRange {
        let source = text as NSString
        func position(_ offset: Int) -> TextPosition {
            var line = 0
            var lineStart = 0
            var index = 0
            while index < offset {
                if source.character(at: index) == 10 {
                    line += 1
                    lineStart = index + 1
                }
                index += 1
            }
            return TextPosition(line: line, column: offset - lineStart, utf16Offset: offset)
        }
        return EditorIntelligence.TextRange(start: position(range.location), end: position(range.location + range.length))
    }

    // MARK: - Regular expressions

    private static func matches(
        _ pattern: String, in text: String, options: NSRegularExpression.Options = []
    ) -> [NSTextCheckingResult] {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        return expression.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }

    private static func firstMatch(
        _ pattern: String, in text: String, options: NSRegularExpression.Options = []
    ) -> NSTextCheckingResult? {
        matches(pattern, in: text, options: options).first
    }
}
