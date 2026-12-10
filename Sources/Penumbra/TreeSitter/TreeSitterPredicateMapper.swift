import Foundation
import OSLog

private let predicateLog = Logger(subsystem: "Penumbra", category: "TreeSitterQuery")

enum TreeSitterPredicateMapper {
    struct MapResult {
        let properties: [String: String]
        let textPredicates: [TreeSitterTextPredicate]
    }

    static func map(_ predicates: [TreeSitterPredicate]) -> MapResult {
        var properties: [String: String] = [:]
        var textPredicates: [TreeSitterTextPredicate] = []
        for predicate in predicates {
            switch predicate.name {
            case "set!":
                if let property = self.property(fromSetSteps: predicate.steps) {
                    properties[property.name] = property.value
                }
            case "offset!":
                // `#offset!` adjusts an injection range. Leaving it unrecognized would drop the
                // whole match; the range stays the captured node's until offset is applied.
                break
            case "eq?":
                textPredicates.append(self.textPredicate(fromEqSteps: predicate.steps, isPositive: true)
                    ?? malformed(predicate.name))
            case "not-eq?":
                textPredicates.append(self.textPredicate(fromEqSteps: predicate.steps, isPositive: false)
                    ?? malformed(predicate.name))
            case "match?":
                textPredicates.append(self.textPredicate(fromMatchSteps: predicate.steps, isPositive: true)
                    ?? malformed(predicate.name))
            case "not-match?":
                textPredicates.append(textPredicate(fromMatchSteps: predicate.steps, isPositive: false)
                    ?? malformed(predicate.name))
            default:
                let parameters = TreeSitterTextPredicate.UnsupportedParameters(name: predicate.name)
                textPredicates.append(.unsupported(parameters))
            }
        }
        return MapResult(properties: properties, textPredicates: textPredicates)
    }
}

private extension TreeSitterPredicateMapper {
    /// A filter with the wrong shape (a hand-written or third-party query) is treated like an
    /// unknown predicate: its pattern matches nothing, and the rest of the query still runs.
    private static func malformed(_ name: String) -> TreeSitterTextPredicate {
        predicateLog.error("Malformed predicate #\(name, privacy: .public); its pattern is ignored.")
        return .unsupported(.init(name: name))
    }

    /// `#set!` takes a key and an optional value: `(#set! injection.combined)` is valid.
    private static func property(fromSetSteps steps: [TreeSitterPredicate.Step]) -> (name: String, value: String)? {
        if steps.count == 1, case let .string(name) = steps[0] {
            return (name, "")
        }
        guard steps.count == 2, case let .string(name) = steps[0], case let .string(value) = steps[1] else {
            predicateLog.error("Malformed predicate #set!; the property is ignored.")
            return nil
        }
        return (name, value)
    }

    private static func textPredicate(fromEqSteps steps: [TreeSitterPredicate.Step], isPositive: Bool) -> TreeSitterTextPredicate? {
        guard steps.count == 2 else {
            return nil
        }
        switch (steps[0], steps[1]) {
        case let (.capture(captureIndex), .string(value)):
            return .captureEqualsString(.init(captureIndex: captureIndex, string: value, isPositive: isPositive))
        case let (.capture(lhsCaptureIndex), .capture(rhsCaptureIndex)):
            return .captureEqualsCapture(.init(lhsCaptureIndex: lhsCaptureIndex, rhsCaptureIndex: rhsCaptureIndex, isPositive: isPositive))
        default:
            return nil
        }
    }

    private static func textPredicate(fromMatchSteps steps: [TreeSitterPredicate.Step], isPositive: Bool) -> TreeSitterTextPredicate? {
        guard steps.count == 2, case let .capture(captureIndex) = steps[0], case let .string(value) = steps[1] else {
            return nil
        }
        return .captureMatchesPattern(.init(captureIndex: captureIndex, pattern: value, isPositive: isPositive))
    }
}
