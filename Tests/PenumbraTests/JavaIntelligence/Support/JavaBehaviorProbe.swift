import EditorIntelligence
import Foundation
@testable import JavaIntelligence
import XCTest

/// Compiles a Java fixture with `javac`, runs one of its classes, and returns what it printed. A
/// refactoring preserves behavior only when the program prints the same thing before and after it,
/// which compiling alone cannot show (a setter that assigns its parameter to itself compiles).
enum JavaBehaviorProbe {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// `files` maps paths relative to the source root (`p/Main.java`) to their text.
    static func output(of files: [String: String], mainClass: String) throws -> String {
        let jdk = try ParityTestSupport.requireJDK()
        let javac = try XCTUnwrap(jdk.javac)
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("java-behavior-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let sources = work.appendingPathComponent("src", isDirectory: true)
        let classes = work.appendingPathComponent("classes", isDirectory: true)
        try FileManager.default.createDirectory(at: classes, withIntermediateDirectories: true)

        var paths: [String] = []
        for (name, text) in files {
            let url = sources.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            paths.append(url.path)
        }
        _ = try launch(javac, ["-nowarn", "-d", classes.path] + paths.sorted(), in: work, step: "javac")
        let java = jdk.home.appendingPathComponent("bin/java")
        return try launch(java, ["-cp", classes.path, mainClass], in: work, step: "java")
    }

    /// The fixture's files after `edit`, changed the way the app's applier changes them: text edits by
    /// line and column, then creations, renames and deletions. Names are relative to `root`.
    static func applying(_ edit: WorkspaceEdit, to files: [String: String], root: URL) throws -> [String: String] {
        let prefix = root.standardizedFileURL.path + "/"
        func name(_ url: URL) -> String {
            let path = url.standardizedFileURL.path
            return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
        }
        var result = files
        for creation in edit.fileCreations {
            result[name(creation.url)] = creation.contents
        }
        for url in edit.affectedURLs {
            let key = name(url)
            guard let text = result[key] else { throw Failure(description: "The edit touches unknown file \(key)") }
            result[key] = try WorkspaceEdit.apply(edit.orderedEdits(for: url), to: text)
        }
        for rename in edit.fileRenames {
            result[name(rename.to)] = result.removeValue(forKey: name(rename.from))
        }
        for url in edit.fileDeletions {
            result.removeValue(forKey: name(url))
        }
        return result
    }

    private static func launch(_ executable: URL, _ arguments: [String], in directory: URL, step: String) throws -> String {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let output = directory.appendingPathComponent("\(step).out")
        let errors = directory.appendingPathComponent("\(step).err")
        for url in [output, errors] {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        process.standardOutput = try FileHandle(forWritingTo: output)
        process.standardError = try FileHandle(forWritingTo: errors)
        try process.run()
        process.waitUntilExit()
        let printed = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
        guard process.terminationStatus == 0 else {
            let message = (try? String(contentsOf: errors, encoding: .utf8)) ?? ""
            throw Failure(description: "\(step) failed with status \(process.terminationStatus):\n\(message)\(printed)")
        }
        return printed
    }
}

/// Expects a refactoring plan to leave a program's output unchanged.
extension XCTestCase {
    /// Runs `fixture`, applies `plan` with its default selection, runs it again, and compares. The plan
    /// must not be blocked. Returns the files after the edit.
    @discardableResult
    func assertBehaviorPreserved(
        _ plan: WorkspaceEditPlan, fixture: JavaReferenceFixture, mainClass: String = "p.Main",
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> [String: String] {
        if let blocked = plan.blockingError {
            XCTFail("The refactoring was refused: \(blocked)", file: file, line: line)
            return fixture.sources
        }
        let before = try JavaBehaviorProbe.output(of: fixture.sources, mainClass: mainClass)
        let changed = try JavaBehaviorProbe.applying(plan.workspaceEdit(), to: fixture.sources, root: fixture.root)
        do {
            let after = try JavaBehaviorProbe.output(of: changed, mainClass: mainClass)
            XCTAssertEqual(after, before, "Behavior changed:\n\(Self.listing(changed))", file: file, line: line)
        } catch {
            XCTFail("\(error)\n\(Self.listing(changed))", file: file, line: line)
        }
        return changed
    }

    /// For cases where refusing is as correct as transforming: a refused plan passes (and is returned for
    /// the caller to check its message), a transformed one must preserve behavior.
    func assertBehaviorPreservedOrRefused(
        _ plan: WorkspaceEditPlan, fixture: JavaReferenceFixture, mainClass: String = "p.Main",
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        guard plan.blockingError == nil else {
            return
        }
        try assertBehaviorPreserved(plan, fixture: fixture, mainClass: mainClass, file: file, line: line)
    }

    private static func listing(_ files: [String: String]) -> String {
        files.sorted { $0.key < $1.key }.map { "----- \($0.key)\n\($0.value)" }.joined(separator: "\n")
    }
}
