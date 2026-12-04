import Foundation

/// A method contract in the JetBrains `@Contract` language, read from the annotation's `value` string:
/// `"null -> fail"`, `"_, !null -> !null"`, `"null -> false; !null -> true"`, `"-> new"`, `"_ -> this"`.
///
/// A clause says: when the arguments match, the result (or the fact that the call throws) is as stated. The list is not
/// promised to be complete, so only what a clause says is used, never what its absence suggests.
struct JavaContract: Equatable {
    enum Argument: Equatable { case any, null, notNull, `true`, `false` }
    enum Effect: Equatable { case any, null, notNull, `true`, `false`, fail, new, this, parameter(Int) }
    struct Clause: Equatable {
        var arguments: [Argument]
        var effect: Effect

        /// The one argument a clause constrains, with its position; nil when it constrains none or several.
        var onlyConstraint: (index: Int, argument: Argument)? {
            let constrained = arguments.enumerated().filter { $0.element != .any }
            guard constrained.count == 1, let first = constrained.first else { return nil }
            return (first.offset, first.element)
        }

        var constrainsNothing: Bool { arguments.allSatisfy { $0 == .any } }
    }

    var clauses: [Clause]

    /// Nil for a malformed contract: a clause this reader does not understand drops the whole contract, which is silence.
    static func parse(_ text: String) -> JavaContract? {
        var clauses: [Clause] = []
        for raw in text.split(separator: ";", omittingEmptySubsequences: true) {
            guard let arrow = raw.range(of: "->") else { return nil }
            let argumentText = raw[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
            let effectText = raw[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            var arguments: [Argument] = []
            if !argumentText.isEmpty {
                for token in argumentText.split(separator: ",", omittingEmptySubsequences: false) {
                    switch token.trimmingCharacters(in: .whitespaces) {
                    case "_", "?": arguments.append(.any)
                    case "null": arguments.append(.null)
                    case "!null": arguments.append(.notNull)
                    case "true": arguments.append(.true)
                    case "false": arguments.append(.false)
                    default: return nil
                    }
                }
            }
            let effect: Effect
            switch effectText {
            case "_": effect = .any
            case "null": effect = .null
            case "!null": effect = .notNull
            case "true": effect = .true
            case "false": effect = .false
            case "fail": effect = .fail
            case "new": effect = .new
            case "this": effect = .this
            default:
                guard effectText.hasPrefix("param"), let number = Int(effectText.dropFirst(5)), number >= 1 else { return nil }
                effect = .parameter(number)
            }
            clauses.append(Clause(arguments: arguments, effect: effect))
        }
        return clauses.isEmpty ? nil : JavaContract(clauses: clauses)
    }

    /// The contract written on a method declaration (`@Contract("…")` or `@Contract(value = "…")`, by simple name), if any.
    static func of(method: SyntaxNode) -> JavaContract? {
        annotationText(of: method).flatMap(parse)
    }

    /// The text inside `@Contract("…")` on a declaration, unparsed (what a stub keeps).
    static func annotationText(of method: SyntaxNode) -> String? {
        guard ProcessInfo.processInfo.environment["UMBRA_JAVA_CONTRACT_ANNOTATION"] != "0" else { return nil }
        guard let modifiers = method.firstNamedChild(ofType: "modifiers") else { return nil }
        for annotation in modifiers.children where annotation.type == "annotation" {
            guard let name = annotation.child(byFieldName: "name")?.text, name == "Contract" || name.hasSuffix(".Contract"),
                  let arguments = annotation.child(byFieldName: "arguments") else { continue }
            for argument in arguments.namedChildren {
                var literal: SyntaxNode?
                if argument.type == "string_literal" {
                    literal = argument
                } else if argument.type == "element_value_pair", argument.child(byFieldName: "key")?.text == "value" {
                    literal = argument.child(byFieldName: "value")
                }
                guard let literal, literal.type == "string_literal", literal.text.count >= 2 else { continue }
                return String(literal.text.dropFirst().dropLast())
            }
        }
        return nil
    }
}
