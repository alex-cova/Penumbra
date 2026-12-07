import Foundation

/// Retry options are task-local. The planner only accepts roots and selectors the caller has verified.
public enum GradleTestRetryPlan {
    public struct IncludedBuild: Codable, Hashable, Sendable {
        public let name: String
        public let path: String

        public init?(name: String, path: String) {
            guard !name.isEmpty, !name.contains(":"), !name.contains("*"), path.hasPrefix("/") else { return nil }
            self.name = name
            self.path = path
        }
    }

    public struct Target: Hashable, Sendable {
        public let task: String
        public let filter: String
        public let includedBuild: IncludedBuild?

        public init(task: String, filter: String, includedBuild: IncludedBuild? = nil) {
            self.task = task
            self.filter = filter
            self.includedBuild = includedBuild
        }
    }

    public struct Invocation: Sendable, Equatable {
        public let tasks: [String]
        public let arguments: [String]
        public let includedBuild: IncludedBuild?
    }

    public static func supportsTaskRerun(_ version: String?) -> Bool {
        version.map { ["7.6.4", "8.14.5", "9.4.1", "9.8.2", "9.9.2"].contains($0) } ?? false
    }

    public static func complete(tasks: [String], arguments: [String], includedBuild: IncludedBuild? = nil) -> Invocation? {
        let selected = tasks.filter { $0 != "--rerun" }
        guard !selected.isEmpty, selected.allSatisfy({ !$0.hasPrefix("-") && !$0.contains("*") }) else { return nil }
        return Invocation(tasks: selected.flatMap { [$0, "--rerun"] }, arguments: arguments, includedBuild: includedBuild)
    }

    public static func granular(targets: Set<Target>, arguments: [String]) -> [Invocation] {
        let shared = droppingSelectors(arguments)
        let valid = targets.filter { $0.task.hasPrefix(":") && !$0.filter.isEmpty && !$0.filter.contains("*") }
        let grouped = Dictionary(grouping: valid) { target in
            target.includedBuild.map { ":\($0.name)\(target.task)" } ?? target.task
        }
        guard grouped.values.allSatisfy({ Set($0.map(\.includedBuild)).count == 1 }) else { return [] }
        return grouped.sorted { $0.key < $1.key }.map { task, targets in
            let filters = targets.map(\.filter).sorted()
            return Invocation(tasks: [task, "--rerun"], arguments: filters.flatMap { ["--tests", $0] } + shared,
                              includedBuild: targets.first?.includedBuild)
        }
    }

    static func droppingSelectors(_ arguments: [String]) -> [String] {
        var result: [String] = []
        var skip = false
        for argument in arguments {
            if skip { skip = false; continue }
            if argument == "--tests" { skip = true; continue }
            if argument.hasPrefix("--tests=") || argument == "--rerun" { continue }
            result.append(argument)
        }
        return result
    }
}
