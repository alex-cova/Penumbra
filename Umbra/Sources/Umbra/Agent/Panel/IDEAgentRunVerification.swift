import AgentKit
import Foundation

/// Whether a run's changes were checked: the last test, check or build call of the run and what it recorded.
/// Pure and read-only: it looks at tool results already in the transcript and never runs anything, so "Tests
/// passed" always names a command that really ran and really succeeded.
enum IDEAgentRunVerification: Equatable {
    case passed(command: String, testsRun: Int?)
    case failed(command: String, detail: String)
    case skipped(reason: String)
    case notRun

    /// One line for the changes card.
    var summary: String {
        switch self {
        case let .passed(command, tests):
            "Tests passed · \(command)" + (tests.map { " (\($0) run)" } ?? "")
        case .failed(let command, _):
            "Tests failed · \(command)"
        case .skipped(let reason):
            "Tests skipped · \(reason)"
        case .notRun:
            "No tests were run"
        }
    }

    var detail: String? {
        if case .failed(_, let detail) = self, !detail.isEmpty {
            return detail
        }
        return nil
    }

    var isFailure: Bool {
        if case .failed = self {
            return true
        }
        return false
    }

    var systemImage: String {
        switch self {
        case .passed:
            "checkmark.circle.fill"
        case .failed:
            "xmark.circle.fill"
        case .skipped, .notRun:
            "minus.circle"
        }
    }

    /// `entries` are the run's own: from its prompt up to its changes card.
    static func make(entries: [IDEAgentEntry]) -> Self {
        for entry in entries.reversed() {
            guard case .toolCall(let name) = entry.kind, let output = entry.output,
                  let command = verifyingCommand(name: name, arguments: entry.text)
            else { continue }
            return result(name: name, command: command, output: output)
        }
        return .notRun
    }

    /// The command of a call that checks the code (`run_tests`, or a Gradle, Maven or shell build that tests), else nil.
    static func verifyingCommand(name: String, arguments: String) -> String? {
        guard let line = commandLine(name: name, arguments: arguments) else {
            return nil
        }
        if name == "run_tests" {
            return line
        }
        let words = Set(line.lowercased().split { !$0.isLetter && $0 != "-" }.map(String.init))
        guard !words.isDisjoint(with: ["test", "check", "verify", "build", "tests"]) else {
            return nil
        }
        // A shell line only counts when it is a build tool's: `echo test` checks nothing.
        let tools = ["gradle", "./gradlew", "mvn", "./mvnw", "gradlew", "mvnw"]
        guard name != "run_command" || tools.contains(where: { line.hasPrefix($0 + " ") || line == $0 }) else {
            return nil
        }
        return line
    }

    /// `IDEAgentToolSummary.commandLine`, plus the `maven` tool's goals.
    private static func commandLine(name: String, arguments: String) -> String? {
        if name == "maven" {
            guard let object = (try? JSONValue(parsing: arguments))?.objectValue else {
                return nil
            }
            let goals = object["goals"]?.arrayValue?.compactMap(\.stringValue) ?? []
            guard !goals.isEmpty else {
                return nil
            }
            let options = object["options"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return (["mvn"] + goals + options).joined(separator: " ")
        }
        return IDEAgentToolSummary.commandLine(name: name, arguments: arguments)
    }

    private static func result(name: String, command: String, output: ToolOutput) -> Self {
        let text = output.text
        if text.contains("Maven skipped the tests") {
            return .skipped(reason: "Maven skipped them (-DskipTests)")
        }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let summaryLine = lines.first { $0.hasPrefix("Tests: ") }
        let shellFailed = name == "run_command" && lines.last.map(Self.shellFailed) == true
        if output.isError || shellFailed || (summaryLine.map(failedCount) ?? 0) > 0 {
            let detail = summaryLine ?? lines.first { !$0.isEmpty && !$0.hasPrefix("`") } ?? ""
            return .failed(command: command, detail: detail)
        }
        return .passed(command: command, testsRun: summaryLine.flatMap(runCount))
    }

    private static func shellFailed(_ line: Substring) -> Bool {
        (line.hasPrefix("[exit code ") && line != "[exit code 0]")
            || line.hasPrefix("[timed out ")
            || line.hasPrefix("[cancelled ")
            || line.hasPrefix("[killed by signal ")
    }

    /// "Tests: 12 run, 2 failed, 0 skipped." -> 12.
    private static func runCount(_ line: String) -> Int? { number(before: " run", in: line) }
    private static func failedCount(_ line: String) -> Int { number(before: " failed", in: line) ?? 0 }

    private static func number(before marker: String, in line: String) -> Int? {
        guard let range = line.range(of: marker) else {
            return nil
        }
        let digits = line[..<range.lowerBound].reversed().prefix { $0.isNumber }.reversed()
        return Int(String(digits))
    }
}
