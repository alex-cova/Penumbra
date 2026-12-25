import Foundation
import SubprocessKit

/// swift-format and SwiftLint: which to use, where they are, and running them on a buffer. Neither
/// runs for a folder the user has not trusted.
enum IDESwiftTools {
    enum FormatterChoice: String, CaseIterable {
        /// swift-format when the project has a `.swift-format`, else the built-in formatter.
        case automatic
        case builtIn
        case swiftFormat
    }

    enum LintChoice: String, CaseIterable {
        /// When the project has a `.swiftlint.yml`.
        case automatic
        case off
        case on
    }

    static let formatterKey = "com.umbra.editor.swiftFormatter"
    static let lintKey = "com.umbra.editor.swiftLint"
    static let hidesDuplicatesKey = "com.umbra.editor.swiftLintHidesDuplicates"
    static let swiftFormatPathKey = "umbra.swift.swiftFormatPath"
    static let swiftLintPathKey = "umbra.swift.swiftLintPath"

    static let formatConfigName = ".swift-format"
    static let lintConfigName = ".swiftlint.yml"

    static func formatterChoice(_ defaults: UserDefaults = .standard) -> FormatterChoice {
        defaults.string(forKey: formatterKey).flatMap(FormatterChoice.init(rawValue:)) ?? .automatic
    }

    static func lintChoice(_ defaults: UserDefaults = .standard) -> LintChoice {
        defaults.string(forKey: lintKey).flatMap(LintChoice.init(rawValue:)) ?? .automatic
    }

    /// The nearest `name` in `file`'s folder or above it, no higher than `root`.
    static func configuration(named name: String, for file: URL, root: URL) -> URL? {
        let top = root.standardizedFileURL.path
        var folder = file.standardizedFileURL.deletingLastPathComponent()
        while folder.path == top || folder.path.hasPrefix(top + "/") {
            let candidate = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            if folder.path == top { break }
            folder = folder.deletingLastPathComponent()
        }
        return nil
    }

    static func swiftFormat(defaults: UserDefaults = .standard) async -> String? {
        if let path = userPath(swiftFormatPathKey, defaults: defaults) { return path }
        var request = SubprocessRequest(executable: "/usr/bin/xcrun", arguments: ["--find", "swift-format"])
        request.timeout = .seconds(15)
        if let result = try? await SubprocessRunner.run(request), result.exit.succeeded {
            let path = result.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return onSearchPath("swift-format")
    }

    static func swiftLint(defaults: UserDefaults = .standard) -> String? {
        userPath(swiftLintPathKey, defaults: defaults) ?? onSearchPath("swiftlint")
    }

    private static func userPath(_ key: String, defaults: UserDefaults) -> String? {
        guard let path = defaults.string(forKey: key), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    /// PATH, then Homebrew's folders: an app started from the Dock has a short PATH.
    private static func onSearchPath(_ name: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for directory in path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"] {
            let candidate = directory + "/" + name
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    struct Output {
        var succeeded: Bool
        /// The tool did not take the arguments (exit code 64, `EX_USAGE`).
        var rejectedArguments: Bool
        var stdout: String
        var stderr: String
    }

    /// Runs `tool` with `input` on its standard input. Nil when it did not start or timed out.
    static func run(_ tool: String, _ arguments: [String], input: String, directory: URL) async -> Output? {
        var request = SubprocessRequest(executable: tool, arguments: arguments)
        request.workingDirectory = directory
        request.standardInput = .data(Data(input.utf8))
        request.timeout = .seconds(20)
        guard let result = try? await SubprocessRunner.run(request), !Task.isCancelled else { return nil }
        return Output(
            succeeded: result.exit.succeeded, rejectedArguments: result.exit.exitCode == 64,
            stdout: result.stdout.text, stderr: result.stderr.text)
    }
}
