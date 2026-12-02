import EditorIntelligence
import Foundation

/// One parameter of the list Change Method Signature produces: an existing one (by its place in the old list) or a
/// new one.
public struct JavaSignatureParameter: Sendable, Equatable, Codable {
    /// The place in the old parameter list, nil for a new parameter.
    public var oldIndex: Int?
    /// The type as written (`List<String>`, `int[]`, `String...`). An existing parameter keeps the text it has.
    public var type: String
    public var name: String
    /// For a new parameter: the expression every existing call passes. Java has no defaults, so it is required unless
    /// the new parameter is a varargs one (calls then pass nothing).
    public var callSiteValue: String

    public init(oldIndex: Int? = nil, type: String, name: String, callSiteValue: String = "") {
        self.oldIndex = oldIndex
        self.type = type
        self.name = name
        self.callSiteValue = callSiteValue
    }

    var isVarargs: Bool { type.trimmingCharacters(in: .whitespaces).hasSuffix("...") }
}

/// The access level Change Method Signature can give a method.
public enum JavaSignatureVisibility: String, Sendable, Codable, CaseIterable {
    case `public`, protected, packagePrivate, `private`

    /// The keyword as written; package-private has none.
    public var keyword: String? {
        switch self {
        case .public: return "public"
        case .protected: return "protected"
        case .packagePrivate: return nil
        case .private: return "private"
        }
    }

    /// Wider is larger: `public` 3, `protected` 2, package-private 1, `private` 0.
    public var rank: Int {
        switch self {
        case .public: return 3
        case .protected: return 2
        case .packagePrivate: return 1
        case .private: return 0
        }
    }
}

/// The form and the planner share this: the JSON the form hands back and the rules a parameter list must meet.
public enum JavaSignatureChange {
    public static func json(_ parameters: [JavaSignatureParameter]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(parameters), as: UTF8.self)) ?? "[]"
    }

    public static func jsonStrings(_ values: [String]) -> String {
        (try? String(decoding: JSONEncoder().encode(values), as: UTF8.self)) ?? "[]"
    }

    public static func strings(fromJSON json: String?) -> [String]? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([String].self, from: data)
    }

    public static func parameters(fromJSON json: String?) -> [JavaSignatureParameter]? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([JavaSignatureParameter].self, from: data)
    }

    /// Why the list cannot be applied, nil when it can. `oldCount` is the number of parameters the method has now.
    public static func problem(in parameters: [JavaSignatureParameter], oldCount: Int) -> String? {
        var names = Set<String>()
        var usedIndexes = Set<Int>()
        for (position, parameter) in parameters.enumerated() {
            if let problem = RenameTarget.validateIdentifier(parameter.name) { return problem }
            if !names.insert(parameter.name).inserted { return "Two parameters are named \(parameter.name)." }
            if parameter.type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Enter a type for \(parameter.name)."
            }
            if parameter.isVarargs, position != parameters.count - 1 {
                return "A varargs parameter must be the last one."
            }
            if let old = parameter.oldIndex {
                guard (0..<oldCount).contains(old), usedIndexes.insert(old).inserted else {
                    return "The parameter list does not match the method."
                }
            } else if parameter.callSiteValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !parameter.isVarargs {
                return "Enter the value existing calls pass for \(parameter.name)."
            }
        }
        return nil
    }
}
