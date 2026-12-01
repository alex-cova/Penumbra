import EditorIntelligence
import Foundation

typealias EITextRange = EditorIntelligence.TextRange

struct AuditError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct Log {
    let url: URL
    private let handle: FileHandle

    init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    func line(_ text: String) {
        let row = text + "\n"
        print(row, terminator: "")
        fflush(stdout)
        try? handle.write(contentsOf: Data(row.utf8))
    }

    func close() {
        try? handle.close()
    }
}

func milliseconds(_ duration: Duration) -> Int {
    let parts = duration.components
    return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
}

func rssMegabytes() -> Double {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/ps")
    process.arguments = ["-o", "rss=", "-p", String(ProcessInfo.processInfo.processIdentifier)]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    do {
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (Double(text) ?? 0) / 1024
    } catch {
        return -1
    }
}

func position(in text: String, utf16Offset: Int) -> TextPosition {
    let ns = text as NSString
    let bounded = min(max(0, utf16Offset), ns.length)
    let prefix = ns.substring(to: bounded)
    let lines = prefix.components(separatedBy: "\n")
    let line = lines.count - 1
    let column = (lines.last ?? "").utf16.count
    return TextPosition(line: line, column: column, utf16Offset: bounded)
}

func makeDocument(url: URL, text: String, utf16Offset: Int, selection: EITextRange? = nil) -> Document {
    let caret = position(in: text, utf16Offset: utf16Offset)
    let caretRange = EITextRange(start: caret, end: caret)
    return Document(
        url: url,
        displayName: url.lastPathComponent,
        contentSnapshot: TextSnapshot(version: 0, text: text),
        selection: Selection(range: selection ?? caretRange),
        cursor: Cursor(position: caret),
        viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
        languageIdentifier: "java"
    )
}

func javaFiles(under root: URL) -> [URL] {
    guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
        return []
    }
    var files: [URL] = []
    let skip: Set<String> = ["build", ".gradle", ".git", "out"]
    for case let url as URL in enumerator {
        if skip.contains(url.lastPathComponent) {
            enumerator.skipDescendants()
            continue
        }
        if url.pathExtension == "java" { files.append(url) }
    }
    return files.sorted { $0.path < $1.path }
}

func sourceRoots(of fixture: URL) -> [URL] {
    var roots: [URL] = []
    for module in ["api", "core", "app"] {
        for kind in ["main", "test"] {
            let directory = fixture.appendingPathComponent("\(module)/src/\(kind)/java")
            if FileManager.default.fileExists(atPath: directory.path) { roots.append(directory) }
        }
    }
    let problems = fixture.appendingPathComponent("problems/src/main/java")
    if FileManager.default.fileExists(atPath: problems.path) { roots.append(problems) }
    let probes = fixture.appendingPathComponent("probes/src/main/java")
    if FileManager.default.fileExists(atPath: probes.path) { roots.append(probes) }
    return roots
}

/// The caret sits on the last character of the identifier the marker is glued to.
/// Navigation and refactoring classify that character; completion uses ``findCaret``,
/// which is the position just after the prefix.
func symbolCaret(_ marker: String, under root: URL) throws -> (url: URL, offset: Int, text: String) {
    let hit = try findCaret(marker, under: root)
    return (hit.url, max(0, hit.offset - 1), hit.text)
}

func findCaret(_ marker: String, under root: URL) throws -> (url: URL, offset: Int, text: String) {
    let token = "/*CARET:\(marker)*/"
    for url in javaFiles(under: root) {
        let text = try String(contentsOf: url, encoding: .utf8)
        guard let range = text.range(of: token),
              let utf16 = range.lowerBound.samePosition(in: text.utf16) else { continue }
        let offset = text.utf16.distance(from: text.utf16.startIndex, to: utf16)
        return (url, offset, text)
    }
    throw AuditError("missing marker \(marker)")
}

func extractSelection(in text: String, name: String) throws -> EITextRange {
    let lines = text.components(separatedBy: "\n")
    guard let startLine = lines.firstIndex(where: { $0.contains("// EXTRACT:\(name)") }),
          let endLine = lines.firstIndex(where: { $0.contains("// EXTRACT:end") }),
          endLine > startLine + 1 else {
        throw AuditError("missing extract range \(name)")
    }
    var offset = 0
    var lineOffsets: [Int] = []
    let ns = text as NSString
    var index = 0
    lineOffsets.append(0)
    while index < ns.length {
        if ns.character(at: index) == 10 {
            lineOffsets.append(index + 1)
        }
        index += 1
    }
    _ = offset
    let start = lineOffsets[startLine + 1]
    let end = lineOffsets[endLine]
    return EITextRange(start: position(in: text, utf16Offset: start), end: position(in: text, utf16Offset: end))
}

func copyTree(_ source: URL, to destination: URL) throws {
    if FileManager.default.fileExists(atPath: destination.path) {
        try FileManager.default.removeItem(at: destination)
    }
    try FileManager.default.copyItem(at: source, to: destination)
}

func apply(plan: WorkspaceEditPlan) throws -> String {
    if let blocking = plan.blockingError {
        throw AuditError("blocked: \(blocking)")
    }
    let edit = plan.workspaceEdit()
    var notes: [String] = []
    notes.append("edits=\(edit.editCount) files=\(edit.changes.count) renames=\(edit.fileRenames.count) creations=\(edit.fileCreations.count) deletions=\(edit.fileDeletions.count) warnings=\(plan.warnings.count) ambiguous=\(plan.entries.filter(\.isAmbiguous).count)")
    if !plan.warnings.isEmpty {
        notes.append("warning=\(plan.warnings.joined(separator: " | "))")
    }
    for (url, edits) in edit.changes {
        let text = try String(contentsOf: url, encoding: .utf8)
        let updated = try WorkspaceEdit.apply(edits, to: text)
        try updated.write(to: url, atomically: true, encoding: .utf8)
    }
    let manager = FileManager.default
    for rename in edit.fileRenames {
        try manager.createDirectory(at: rename.to.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: rename.to.path) {
            try manager.removeItem(at: rename.to)
        }
        try manager.moveItem(at: rename.from, to: rename.to)
    }
    for creation in edit.fileCreations {
        try manager.createDirectory(at: creation.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try creation.contents.write(to: creation.url, atomically: true, encoding: .utf8)
    }
    for url in edit.fileDeletions where manager.fileExists(atPath: url.path) {
        try manager.removeItem(at: url)
    }
    return notes.joined(separator: " ")
}

func runProcess(_ executable: String, arguments: [String], directory: URL? = nil, environment: [String: String]? = nil) -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let directory { process.currentDirectoryURL = directory }
    if let environment { process.environment = environment }
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    do {
        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        return (process.terminationStatus, text)
    } catch {
        return (-1, String(describing: error))
    }
}

func which(_ name: String) -> String? {
    let (status, output) = runProcess("/usr/bin/which", arguments: [name])
    let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
    guard status == 0, !path.isEmpty else { return nil }
    return path
}

func tail(_ text: String, lines: Int = 30) -> String {
    let rows = text.split(separator: "\n", omittingEmptySubsequences: false)
    return rows.suffix(lines).joined(separator: "\n")
}

func percentile(_ samples: [Int], _ fraction: Double) -> Int {
    guard !samples.isEmpty else { return -1 }
    let sorted = samples.sorted()
    let index = min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded()))
    return sorted[index]
}

func median(_ samples: [Int]) -> Int { percentile(samples, 0.5) }
